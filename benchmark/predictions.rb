# frozen_string_literal: true

# Freeze the evidence at FROM and test first decisions in [FROM, UNTIL).
# --names uses the set of candidates in names.yml under the given cutoff.
require 'optparse'
require 'yaml'
require_relative '../lib/blade_mcp'

names = title_only = without_history = false
parser = OptionParser.new do |opts|
  opts.banner = 'Usage: bundle exec ruby benchmark/predictions.rb [--title-only | --without-history] FROM UNTIL | --names CUTOFF'
  opts.on('--without-history', 'Give the chat model the same question without past decisions') { without_history = true }
  opts.on('--names CUTOFF', 'Judge names using evidence before the given date') { |value| names = value }
  opts.on('--title-only', 'Use only the local model, without calling Heroku') { title_only = true }
end
parser.parse!
abort parser.help if without_history && title_only

def cutoff(value)
  date = Date.iso8601(value)
  Time.utc(date.year, date.month, date.day)
end

db = BladeMcp::DB.connect
statements = BladeMcp::Statements.new(db)
if names
  abort parser.help if title_only || !ARGV.empty?
  before = cutoff(names)
  cases = YAML.load_file(File.join(__dir__, 'names.yml')).fetch(names) { abort 'Unknown cutoff in names.yml' }
  questions = cases.map do |issue, note, answer, name, title|
    {issue_id: issue, note:, title:, name:, answer:}
  end
else
  abort parser.help unless ARGV.size == 2
  before, finish = ARGV.map { |value| cutoff(value) }
  questions = BladeMcp::Forecast.history(db, before: finish).select { _1[:decided] >= before }.map do |row|
    row.merge(answer: row[:kind] == 'accepted' ? 'accept' : 'reject')
  end
end
abort 'No matching decisions' if questions.empty?
unless title_only
  chat = BladeMcp::Predictor.chat or abort 'INFERENCE_URL and INFERENCE_KEY are required'
  search = BladeMcp::Search.new(statements, embedder: BladeMcp::Inference::Embedding.from_env,
                                           reranker: BladeMcp::Inference::Rerank.from_env)
end
predictor = BladeMcp::Predictor.new(statements, chat:, search:)
results = questions.map do |q|
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  result = if without_history
             predictor.assess(q[:title], name: q[:name]) || {prediction: 'unknown'}
           else
             predictor.call(q[:title], issue: q[:issue_id], name: q[:name], before:)
           end
  seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  record = q.slice(:issue_id, :note, :name, :answer).merge(result.except(:precedents), seconds: seconds.round(3))
  puts JSON.generate(record)
  record
end
counts = results.map { _1[:answer] }.tally
correct = results.count { _1[:answer] == _1[:prediction] }
scored = results.select { _1[:score] }
brier = scored.sum { |r| (r[:score] - (r[:answer] == 'accept' ? 1 : 0))**2 }.fdiv(scored.size) unless scored.empty?
warn JSON.generate(total: results.size, correct:, majority: counts.values.max, unknown: results.size - scored.size,
                   actual: counts, correct_by_class: results.select { _1[:answer] == _1[:prediction] }.map { _1[:answer] }.tally,
                   brier: brier&.round(4), models: results.filter_map { _1[:model] }.tally,
                   median_seconds: results.map { _1[:seconds] }.sort[results.size / 2])
