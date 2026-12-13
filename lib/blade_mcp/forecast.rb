# frozen_string_literal: true

module BladeMcp
  # Estimates acceptance conditional on matz making an explicit decision on a Ruby Feature.
  class Forecast
    # The current issue description can contain the resolution. Only the original
    # notification subject is available as it was before the decision.
    HISTORY = <<~SQL
      WITH decisions AS (
        SELECT n.issue_id, min(s.date) AS decided, min(s.kind) AS kind,
               (array_agg(s.id ORDER BY s.date, s.id))[1] AS id
        FROM statements s JOIN redmine_notes n USING (journal_id)
        WHERE n.by_matz AND NOT s.reported AND n.tracker = 'Feature'
          AND s.kind IN ('accepted', 'rejected') AND s.date < ?
        GROUP BY n.issue_id
        HAVING min(s.kind) = max(s.kind)
      ), proposals AS (
        SELECT DISTINCT ON (issue) issue, subject, date
        FROM messages WHERE notification AND issue IS NOT NULL AND date IS NOT NULL
        ORDER BY issue, date, id
      )
      SELECT d.*, p.subject FROM decisions d JOIN proposals p ON p.issue = d.issue_id
      WHERE p.date < d.decided ORDER BY d.decided, d.issue_id
    SQL

    # Related words share a coefficient even if a specific term is rare.
    TOPICS = {
      runtime: /optim|performan|cache|speed|efficient|memory|jit\b|\bgc\b|interpreter|rubyvm|\bvm\b|ractor|scheduler|fiber|native|internals?|faster|高速|最適化|性能/,
      system: /socket|thread|process|timeout|buffer|encoding|unicode|regexp|\bio\b|file|dir\b|path|windows|linux|platform|blocking|pid\b|\bos\b|ファイル|正規表現|スレッド/,
      tooling: /debug|trace|error message|warning|profil|crash|backtrace|ripper|parser|prism|\bast\b|coverage|diagnost|警告|エラーメッセージ/,
      distribution: /extension|compil|build|bundl|wasm|gcc|mkmf|library|porting|\bc api|rb_|\.c\b|\.h\b|release|拡張|ビルド/,
      syntax: /syntax|expression|notation|literal|operator|shorthand|keyword(?! arg)|sigil|sugar|modifier|statement|\bdef\b|assignment|heredoc|implicit|構文|演算子|リテラル|暗黙|代入/,
      alias: /alias|rename|synonym|shorter|abbreviat|別名|改名|リネーム|エイリアス/,
      common: /\b(?:object|kernel|boolean|nilclass|basicobject|trueclass|falseclass|nil|false|true)\b|トップレベル/,
      collection: /array|hash|range|enumerab|enumerat|string|symbol|numeric|integer|float|math|配列|文字列|ハッシュ/,
      change: /replac|remove|deprecat|delet|change|instead|drop |default|abolish|廃止|削除|変更|デフォルト/,
      option: /option|argument|parameter|support|allow|enable|extend|accept|引数|オプション|対応/,
      method: /[a-z][#.][a-z_]+/,
      implementation: /\[patch\]|implement|introduce|proposal to merge|add support|実装/
    }.freeze

    STOP_WORDS = %w[to the as is of it in be with by for using on that how or and if from are into an when can not
                    at this should new ruby method methods proposal feature would needs add].freeze

    # Returns one labeled subject per issue as of the exclusive cutoff.
    def self.history(db, before: Time.now)
      db.fetch(HISTORY, before).filter_map do |row|
        title = row.delete(:subject).to_s[/\bFeature\s*#\d+\]\s*(?:\(\w+\)|\[\w+\])?\s*(.+)/i, 1]
        row.merge(title: title.strip) unless title.to_s.strip.empty?
      end
    end

    # Returns a direction and marks close calls on the same scale for both models.
    def self.verdict(score)
      {prediction: score >= 0.5 ? 'accept' : 'reject', score:, uncertain: (score - 0.5).abs < 0.13}
    end

    # Fits a regularized logistic regression to the observed decisions.
    def initialize(history)
      @history = history
      @inputs = history.map { |row| features(row[:title]) }
      @frequency = @inputs.flatten.tally
      @counts = history.map { _1[:kind] }.tally
      @weights = Hash.new(0.0)
      fit if @counts.size == 2
    end

    # Estimates a proposal from its title and identifies related training examples.
    def call(proposal)
      terms = features(proposal)
      return {prediction: 'unknown', reason: 'Insufficient history'} if @counts.size < 2
      matches = neighbors(terms)
      return {prediction: 'unknown', reason: 'No matching terms'} if matches.empty?

      self.class.verdict(probability(terms).round(4)).merge(model: 'title', training: @counts, precedents: matches)
    end

    private

    def features(title)
      text = title.downcase
      TOPICS.filter_map { |topic, pattern| topic if text.match?(pattern) } + text.scan(/[a-z][a-z_]+/).uniq
    end

    def probability(terms)
      1.0 / (1 + Math.exp(-@weights[:bias] - terms.sum { |term| @weights[term] }))
    end

    def fit
      labels = @history.map { _1[:kind] == 'accepted' ? 1 : 0 }
      step = 2.0 / [@inputs.size, 50].max
      50.times do
        gradient = Hash.new(0.0)
        @inputs.each_with_index do |terms, i|
          error = labels[i] - probability(terms)
          gradient[:bias] += error
          terms.each { |term| gradient[term] += error }
        end
        gradient.each { |term, g| @weights[term] += step * (g - 3 * @weights[term]) }
      end
    end

    def neighbors(terms)
      terms -= STOP_WORDS
      @inputs.each_with_index.filter_map do |tokens, i|
        shared = tokens & terms
        next if shared.empty?
        similarity = shared.sum { |term| Math.log(1.0 + @inputs.size.fdiv(@frequency[term])) } / Math.sqrt(tokens.size)
        [similarity, i]
      end.max(5).map { |_, i| @history[i] }
    end
  end
end
