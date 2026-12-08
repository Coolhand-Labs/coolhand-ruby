# frozen_string_literal: true

module Coolhand
  # Ambient workload/template identity and caller-supplied `client_unique_id` for captured calls, set
  # with {Coolhand.with_context}. The interceptor snapshots {current} on the calling thread before a
  # log is queued, because the background log worker does not inherit thread-locals. See
  # docs/declared_workloads.md.
  module DeclaredContext
    THREAD_KEY = :coolhand_declared_context

    # The fields the server accepts under `declared.workload` / `declared.template`; anything else
    # is dropped here rather than sent.
    WORKLOAD_FIELDS = %i[id key name description].freeze
    TEMPLATE_FIELDS = %i[id key name].freeze

    module_function

    # A frozen Hash, or nil when no context is active.
    def current
      Thread.current[THREAD_KEY]
    end

    def clear!
      Thread.current[THREAD_KEY] = nil
    end

    # Each field is replaced wholesale by the innermost block that sets it. Hashes are not merged
    # key by key: `{ id: x }` merged with `{ key: y }` would declare both, and the server prefers `id`.
    # A template belongs to a workload, so a block that declares a workload without a template does
    # not inherit the outer one; it would pair the new workload with a template from another.
    # The experiment tag is replaced as a whole too, and an invalid one clears the outer tag rather than
    # letting the block's calls count toward the outer arm.
    def with(reporter: nil, workload: nil, template: nil, client_unique_id: nil, experiment_key: nil, arm: nil,
      fingerprint: nil, pair_id: nil)
      previous = current
      experiment = experiment_tag(experiment_key, arm, fingerprint, pair_id)
      declared = {
        reporter: normalize_reporter(reporter),
        workload: normalize_part(:workload, workload, WORKLOAD_FIELDS),
        template: normalize_part(:template, template, TEMPLATE_FIELDS),
        client_unique_id: normalize_client_unique_id(client_unique_id),
        experiment: (experiment unless experiment == INHERIT)
      }.compact
      inherited = previous || {}
      inherited = inherited.except(:template) if declared.key?(:workload) && !declared.key?(:template)
      inherited = inherited.except(:experiment) unless experiment == INHERIT
      merged = inherited.merge(declared)
      ensure_template_has_workload!(merged)
      Thread.current[THREAD_KEY] = merged.empty? ? nil : merged.freeze
      yield
    ensure
      Thread.current[THREAD_KEY] = previous
    end

    def normalize_reporter(reporter)
      return nil if reporter.nil?

      reporter.to_s
    end

    # Mirrors the server's `DeclaredExperimentTag`, which drops a tag it can't take with a warning.
    MAX_EXPERIMENT_KEY_LENGTH = 255
    MAX_ARM_LENGTH = 100
    EXPERIMENT_TAG_FORMAT = %r{\A[A-Za-z0-9][A-Za-z0-9_.:#/?!-]*\z}
    MAX_FINGERPRINT_LENGTH = 64
    FINGERPRINT_FORMAT = /\A[0-9a-f]{1,#{MAX_FINGERPRINT_LENGTH}}\z/
    MAX_PAIR_ID_LENGTH = 255
    INHERIT = :inherit
    @experiment_warning_mutex = Mutex.new
    @warned_invalid_experiment = false

    # `{ key:, arm:, fingerprint:, pair_id: }` (the last two only when given), INHERIT when none of the
    # four is given, or nil for an invalid tag. A bad tag never raises: it must not break the caller's LLM
    # call, and the warning is written once per process because apps wrap every call.
    def experiment_tag(key, arm, fingerprint, pair_id = nil)
      return INHERIT if [key, arm, fingerprint, pair_id].all?(&:nil?)

      pair_id = pair_id.to_s if pair_id.is_a?(Integer)

      if valid_experiment_tag?(key, arm, fingerprint, pair_id)
        tag = { key: key, arm: arm, fingerprint: fingerprint, pair_id: pair_id }.compact
        return tag.transform_values { |v| v.dup.freeze }.freeze
      end

      warn_invalid_experiment
      nil
    end

    def valid_experiment_tag?(key, arm, fingerprint, pair_id)
      valid_string?(key, MAX_EXPERIMENT_KEY_LENGTH, EXPERIMENT_TAG_FORMAT) &&
        valid_string?(arm, MAX_ARM_LENGTH, EXPERIMENT_TAG_FORMAT) &&
        (fingerprint.nil? || valid_string?(fingerprint, MAX_FINGERPRINT_LENGTH, FINGERPRINT_FORMAT)) &&
        (pair_id.nil? || valid_string?(pair_id, MAX_PAIR_ID_LENGTH, EXPERIMENT_TAG_FORMAT))
    end

    def warn_invalid_experiment
      first = @experiment_warning_mutex.synchronize do
        !@warned_invalid_experiment && (@warned_invalid_experiment = true)
      end
      return unless first

      Coolhand.log "Ignoring experiment tag: it needs an experiment_key (at most #{MAX_EXPERIMENT_KEY_LENGTH} " \
                   "characters) and an arm (at most #{MAX_ARM_LENGTH}) made of letters, digits and _.:#/?!-, " \
                   "an optional fingerprint of 1-#{MAX_FINGERPRINT_LENGTH} lowercase hex characters, and an " \
                   "optional pair_id (at most #{MAX_PAIR_ID_LENGTH} characters, like the experiment_key). Later " \
                   "invalid tags are dropped without a warning."
    end

    # The caller's own id for the next logged request(s), so feedback can find them by
    # `create_feedback(client_unique_id:)`. Unlike a workload key, a bad value is dropped rather than
    # raised: a correlation id must never break the caller's LLM call, and a value the server may
    # refuse (over-long, control characters) should not put the whole log at risk.
    MAX_CLIENT_UNIQUE_ID_LENGTH = 255
    CLIENT_UNIQUE_ID_FORMAT = /\A[^\p{Cntrl}\p{Cf}]*[^\p{Cntrl}\p{Cf}[:space:]][^\p{Cntrl}\p{Cf}]*\z/

    def normalize_client_unique_id(value)
      return nil if value.nil?
      return value.dup.freeze if valid_string?(value, MAX_CLIENT_UNIQUE_ID_LENGTH, CLIENT_UNIQUE_ID_FORMAT)

      Coolhand.log "Ignoring client_unique_id: expected a non-blank String of at most " \
                   "#{MAX_CLIENT_UNIQUE_ID_LENGTH} characters with no control or invisible characters"
      nil
    end

    # Mirrors the server's key rules: at most 255 characters, no control or invisible characters, no
    # leading or trailing whitespace, and no leading, trailing or doubled "/". The server answers a
    # bad key with a 422 that rejects the whole log, so it is checked here, before the call is made.
    MAX_KEY_LENGTH = 255
    KEY_FORMAT = %r{
      \A(?!/)(?!.*//)
      [^\p{Cntrl}\p{Cf}[:space:]]
      (?:[^\p{Cntrl}\p{Cf}]*[^\p{Cntrl}\p{Cf}[:space:]])?
      (?<!/)\z
    }x

    def valid_key?(key)
      valid_string?(key, MAX_KEY_LENGTH, KEY_FORMAT)
    end

    def valid_string?(value, max_length, format)
      value.is_a?(String) && value.length <= max_length && format.match?(value)
    rescue ArgumentError, EncodingError
      false # a string with a broken or incompatible encoding is not valid
    end

    # A template given by key, with no workload to create it in, is a 422 that drops the log. A
    # template `id` refers to an existing record and needs no workload.
    def ensure_template_has_workload!(declared)
      template = declared[:template]
      return if template.nil? || template.key?(:id) || declared.key?(:workload)

      raise ArgumentError, "template with a :key needs a workload; declare one in this or an enclosing block"
    end

    # Validated up front: the server answers a non-object `workload`/`template` with a 422 for the
    # whole log, which would drop the call from Coolhand rather than just its identity.
    def normalize_part(name, value, fields)
      return nil if value.nil?
      raise ArgumentError, "#{name} must be a Hash, got #{value.class}" unless value.is_a?(Hash)

      part = value.each_with_object({}) do |(k, v), acc|
        field = k.respond_to?(:to_sym) ? k.to_sym : nil
        next unless fields.include?(field) && !v.nil?
        # A blank id refers to nothing and would 422 the log, so it counts as not given.
        next if field == :id && v.to_s.strip.empty?

        acc[field] = v.to_s.dup.freeze
      end
      return nil if part.empty?

      if part.key?(:key) && !valid_key?(part[:key])
        raise ArgumentError, "#{name} key must be at most #{MAX_KEY_LENGTH} printable characters with no " \
                             "surrounding whitespace and no leading, trailing or doubled \"/\""
      end
      unless part.key?(:id) || part.key?(:key)
        raise ArgumentError, "#{name} needs an :id or a :key, got #{value.keys.inspect}"
      end

      part.freeze
    end
  end
end
