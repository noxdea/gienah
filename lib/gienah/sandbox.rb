# frozen_string_literal: true

module Gienah
  module Sandbox
    # What Ruby and common tools need. Others can hold secrets, or options such as RUBYOPT that load
    # files the plugin may not read, so a plugin has to name them.
    ENVIRONMENT = %w[
      PATH HOME USER LOGNAME LANG LANGUAGE TZ TMPDIR TMP TEMP GEM_HOME GEM_PATH
      SYSTEMROOT SYSTEMDRIVE WINDIR COMSPEC PATHEXT USERPROFILE USERNAME APPDATA LOCALAPPDATA PROGRAMDATA
    ].freeze

    module_function

    DANGEROUS = /\A(?:fs\.write:|net:|exec\z|process\.exec\z)/

    def dangerous?(capabilities)
      Array(capabilities).any? { |capability| capability.match?(DANGEROUS) }
    end

    def policy_for(capabilities, root:)
      require "saiph"
      root = File.expand_path(root.to_s)
      reads = []
      writes = []
      network = false
      exec = false
      Array(capabilities).each do |capability|
        case capability
        when /\Afs\.read:(.+)/
          reads << path_for(Regexp.last_match(1), root)
        when /\Afs\.write:(.+)/
          writes << path_for(Regexp.last_match(1), root)
        when /\Anet:/
          network = true
        when "exec", "process.exec"
          exec = true
        end
      end
      # The plugin also loads this library, which can live outside the paths that Saiph always allows.
      library = File.expand_path("..", __dir__)
      Saiph::Policy.new((reads + [root, library]).uniq, writes.uniq, network, exec, environment_names(capabilities))
    end

    def environment_names(capabilities)
      declared = Array(capabilities).filter_map { |capability| capability[/\Aenv:(.+)/, 1] }
      ENV.keys.select { |name| ENVIRONMENT.include?(name.upcase) || name.start_with?("LC_") || declared.include?(name) }
    end

    def available?
      require "saiph"
      Saiph.available?
    rescue LoadError, StandardError
      false
    end

    def ensure_safe!(capabilities)
      raise Error, "OS sandbox is unavailable for dangerous capabilities" if dangerous?(capabilities) && !available?
    end

    def path_for(pattern, root)
      pattern = pattern.sub("${workspaceFolder}", root)
      return root if pattern.include?("*") && !pattern.start_with?("/")

      path = pattern.start_with?("/") ? pattern : File.join(root, pattern)
      wildcard = path.index(/[*?\[]/)
      File.expand_path(wildcard ? path[0...wildcard].sub(%r{[/\\]\z}, "") : path)
    end
    private_class_method :path_for
  end
end
