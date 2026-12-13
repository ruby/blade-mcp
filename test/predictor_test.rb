# frozen_string_literal: true

require 'test_helper'

class PredictorTest < BladeMcp::TestCase
  def setup
    super
    @statements = BladeMcp::Statements.new(db)
  end

  def proposal(issue, title, year: 2020)
    save 'ruby-core', issue, subject: "[ruby-core:#{issue}] [Ruby master Feature##{issue}] #{title}",
                             date: Time.utc(year, 1, 1).rfc2822, headers: {'X-Redmine-Host' => 'bugs.ruby-lang.org'}
  end

  def decision(issue, kind, year: 2021, reported: false, author: 'matz (Yukihiro Matsumoto)')
    journal = db[:redmine_notes].count + 1
    add_note journal, issue_id: issue, author_name: author
    add_statement :journal_id, journal, kind:, date: Time.utc(year, 1, 2), reported:
  end

  def test_history_uses_only_decisions_available_at_cutoff_and_original_subject
    proposal 1, '(Open) Array#first'
    decision 1, 'accepted'
    decision 1, 'accepted'
    decision 1, 'rejected', year: 2024
    proposal 2, 'Too late', year: 2022
    decision 2, 'rejected'
    proposal 3, 'Mixed'
    decision 3, 'accepted'
    decision 3, 'rejected'
    proposal 4, 'Reported'
    decision 4, 'accepted', reported: true
    proposal 5, 'Someone else'
    decision 5, 'accepted', author: 'someone'
    proposal 6, 'Deferred'
    decision 6, 'undecided'
    proposal 7, 'Future'
    decision 7, 'accepted', year: 2023
    rows = BladeMcp::Forecast.history(db, before: Time.utc(2023, 1, 2))
    assert_equal [[1, 'Array#first', 'accepted']], rows.map { _1.values_at(:issue_id, :title, :kind) }
    assert_equal [7], BladeMcp::Forecast.history(db, before: Time.utc(2025)).map { _1[:issue_id] }
  end

  def test_model_learns_the_direction_from_the_examples
    examples = 24.times.map do |i|
      i.even? ? {title: 'Add cache', kind: 'accepted'} : {title: 'Add syntax', kind: 'rejected'}
    end
    model = BladeMcp::Forecast.new(examples)
    assert_equal 'accept', model.call('Optimize cache')[:prediction]
    assert_equal 'reject', model.call('構文を追加する')[:prediction]
    assert_equal 'unknown', model.call('Add something')[:prediction]
    assert_equal 'unknown', BladeMcp::Forecast.new([]).call('Add cache')[:prediction]
    assert_equal 'unknown', BladeMcp::Forecast.new(examples.first(1)).call('Add cache')[:prediction]
  end

  def test_fallback_omits_the_issue_under_consideration
    proposal 1, 'Add cache'
    decision 1, 'accepted'
    proposal 2, 'Add syntax'
    decision 2, 'rejected'
    proposal 3, 'Other syntax'
    decision 3, 'rejected'
    chat = Object.new
    def chat.call_tool(*) = raise BladeMcp::Inference::Error
    result = BladeMcp::Predictor.new(@statements, chat:).call('Add syntax', issue: 3)
    assert_equal 'title', result[:model]
    assert_equal({'accepted' => 1, 'rejected' => 1}, result[:training])
    assert_equal [2], result[:precedents].map { _1[:issue_id] }
  end

  def test_name_is_judged_separately_and_does_not_fall_back_to_feature_acceptance
    decision 1, 'naming'
    decision 2, 'naming', year: 2025
    decision 3, 'naming'
    chat = Struct.new(:model, :input, :answer) do
      def call_tool(_system, user, _tool, max_tokens:)
        self.input = JSON.parse(user)
        [answer, {}]
      end
    end.new('test')
    predictor = BladeMcp::Predictor.new(@statements, chat:)
    run = -> { predictor.call('An Array method called foo', name: 'foo', issue: 3, before: Time.utc(2024)) }
    scores = [{'name' => 'foo', 'acceptance' => 20}, {'name' => 'bar', 'acceptance' => 70}]
    chat.answer = {'scores' => scores, 'reason' => 'May be unclear'}
    result = run.call
    assert_equal 'reject', result[:prediction]
    assert_equal 0.2, result[:score]
    assert_equal [1], result[:precedents].map { _1[:issue_id] }
    assert_equal ['foo'], chat.input['candidates']
    assert_equal 'bar', result[:suggested_name]
    assert_equal 'bar', result[:preferred_name]
    assert_equal 1, chat.input['examples'].size
    refute chat.input.key?('prior')
    scores.first['acceptance'] = 101
    assert_equal 'unknown', run.call[:prediction]
  end

  def test_comparisons_keep_the_original_score_and_hide_candidate_order
    decision 1, 'naming'
    chat = Struct.new(:model, :inputs) do
      def call_tool(_, input, *, **)
        inputs << JSON.parse(input)
        scores = [{'name' => 'foo', 'acceptance' => 55}, {'name' => 'bar', 'acceptance' => 45}]
        [{'reason' => 'Shorter', 'scores' => scores}, {}]
      end
    end.new('test', [])
    search = Object.new
    def search.call(*, **)
      [{id: 10, message_issue: 2, summary: 'Later answer'}, {id: 11, issue_id: 2, summary: 'Other answer'}]
    end
    predictor = BladeMcp::Predictor.new(@statements, chat:, search:)
    results = [%w[foo bar], %w[bar foo]].map do |name, other|
      predictor.call('An Array method', issue: 2, name:, alternatives: [other])
    end
    assert_equal chat.inputs.first, chat.inputs.last
    assert_equal ['bar', 'foo'], chat.inputs.first['candidates']
    assert_equal 1, chat.inputs.first['examples'].size
    assert_equal %w[accept reject], results.map { _1[:prediction] }
    assert_equal %w[foo foo], results.map { _1[:preferred_name] }
    assert results.all? { _1[:close_call] }
    refute results.any? { _1[:suggested_name] }
  end

  def test_incomplete_duplicated_or_invented_rankings_are_discarded
    names = %w[first second]
    [%w[first], %w[first first], %w[first third], %w[first second third]].each do |candidates|
      scores = candidates.map { |name| {'name' => name, 'acceptance' => 60} }
      assert_nil BladeMcp::Naming.result({'scores' => scores}, names)
    end
    scores = names.map { |name| {'name' => name, 'acceptance' => 60} }
    result = BladeMcp::Naming.result({'scores' => scores}, names)
    assert result[:close_call]
    refute result.key?(:preferred_name)
  end
end
