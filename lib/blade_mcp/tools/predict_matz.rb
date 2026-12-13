# frozen_string_literal: true

module BladeMcp
  module Tools
    # Forecasts acceptance of a behavior or ranks spellings for that behavior.
    class PredictMatz < MCP::Tool
      extend Helpers

      tool_name 'predict_matz'
      description 'Estimate whether matz would accept a Ruby feature or a particular name. Give one concrete ' \
                  'proposal per call, including the behavior. Give a name to get a suggested alternative, or supply ' \
                  'alternatives to compare. A forecast is not a ruling. Check uncertain predictions ' \
                  'against the cited precedents. Use search_matz for decisions already made.'
      input_schema(
        properties: {
          proposal: {type: 'string', maxLength: 2000, description: 'Concise feature proposal, ideally an English issue title with API names'},
          name: {type: 'string', maxLength: 120, description: 'If judging a name alone, the exact candidate for the proposed behavior'},
          alternatives: {
            type: 'array', items: {type: 'string', minLength: 1, maxLength: 120}, maxItems: 3, uniqueItems: true,
            description: 'Other candidate spellings to rank alongside name. Omit to generate a challenger.'
          },
          issue: {type: 'integer', minimum: 1, description: 'Exclude this issue when predicting an existing ticket'},
          date_to: DATES[:date_to]
        },
        required: ['proposal']
      )
      annotations(READ_ONLY)

      # The top-level score applies to the supplied name, even when an alternative ranks higher.
      def self.call(proposal:, server_context:, name: nil, alternatives: [], issue: nil, date_to: nil)
        return error_response('proposal must not be empty') if proposal.strip.empty?
        return error_response('alternatives require name') if !name && !alternatives.empty?
        name = name&.strip
        alternatives = alternatives.map(&:strip)
        names = [name, *alternatives].compact
        return error_response('names must be nonempty and distinct') if names.any?(&:empty?) || names.uniq != names
        before = date_range(nil, date_to).last || Time.now
        statements = server_context.fetch(:statements)
        predictor = Predictor.new(statements, chat: server_context[:chat], search: server_context[:matz_search])
        result = predictor.call(proposal, name:, alternatives:, issue:, before:)
        result[:precedents] = result[:precedents].map { |row| statement(row) }
        json_response(result)
      rescue Date::Error
        error_response('date_to must be YYYY-MM-DD')
      end
    end
  end
end
