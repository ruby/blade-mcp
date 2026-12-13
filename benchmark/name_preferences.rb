# frozen_string_literal: true

# For "suggest" the winning spelling is withheld from the list of candidates. For the other
# modes the predictor canonicalizes candidate order before retrieval and scoring.
require 'yaml'
require_relative '../lib/blade_mcp'

without_history = ARGV.delete('--without-history')
mode = ARGV.first || 'compare'
unless %w[compare reverse suggest].include?(mode)
  abort 'Usage: bundle exec ruby benchmark/name_preferences.rb [compare|reverse|suggest] [--without-history]'
end

chat = BladeMcp::Predictor.chat or abort 'INFERENCE_URL and INFERENCE_KEY are required'
statements = BladeMcp::Statements.new(BladeMcp::DB.connect)
search = BladeMcp::Search.new(statements, embedder: BladeMcp::Inference::Embedding.from_env,
                                         reranker: BladeMcp::Inference::Rerank.from_env)
predictor = BladeMcp::Predictor.new(statements, chat:, search:)
groups = YAML.load_file(File.join(__dir__, 'name_preferences.yml'))
results = groups.flat_map do |cutoff, questions|
  date = Date.iso8601(cutoff)
  before = Time.utc(date.year, date.month, date.day)
  questions.map do |issue, note, preferred, other, proposal|
    name, *alternatives = case mode
                          when 'compare' then [other, preferred]
                          when 'reverse' then [preferred, other]
                          when 'suggest' then [other]
                          end
    result = if without_history
               predictor.assess(proposal, name:, alternatives:) || {prediction: 'unknown'}
             else
               predictor.call(proposal, issue:, name:, alternatives:, before:)
             end
    puts JSON.generate(result.except(:precedents).merge(issue:, note:, preferred:, other:, cutoff:))
    result.merge(expected: preferred)
  end
end
warn JSON.generate(mode:, total: results.size, correct: results.count { _1[:preferred_name] == _1[:expected] },
                   suggested_exactly: results.count { _1[:suggested_name] == _1[:expected] },
                   ties: results.count { _1[:close_call] && !_1[:preferred_name] },
                   unknown: results.count { _1[:prediction] == 'unknown' })
