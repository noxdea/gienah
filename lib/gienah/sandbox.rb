# frozen_string_literal: true

require "fileutils"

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
          path = path_for(Regexp.last_match(1), root)
          reads << path if File.exist?(path)
        when /\Afs\.write:(.+)/
          writes << writable_path(Regexp.last_match(1), root)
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

    # The OS grants whole directories, so a pattern stands for the directory above its first wildcard.
    def path_for(pattern, root)
      parts = pattern.sub("${workspaceFolder}") { root }.split("/", -1)
      path = File.expand_path(parts.take_while { |part| !part.match?(/[*?\[]/) }.push("").join("/"), root)
      # A plugin could ship a link in place of a directory that sounds harmless.
      if inside?(path, root) && !inside?(resolve(path), File.realpath(root))
        raise Error, "#{pattern} leads out of the plugin directory through a link"
      end

      path
    end

    def inside?(path, root) = path == root || path.start_with?("#{root}/")

    # The real path, also of a path whose last parts do not exist yet.
    def resolve(path)
      File.exist?(path) || File.symlink?(path) ? File.realpath(path) : File.join(resolve(File.dirname(path)), File.basename(path))
    rescue Errno::ENOENT
      raise Error, "broken link: #{path}"
    end

    def writable_path(pattern, root)
      path = path_for(pattern, root)
      FileUtils.mkdir_p(path) if pattern.match?(/[*?\[]/)
      raise Error, "fs.write path does not exist, declare its directory as in fs.write:logs/**: #{path}" unless File.exist?(path)

      path
    rescue SystemCallError => error
      raise Error, "fs.write directory cannot be created: #{error.message}"
    end
    private_class_method :path_for, :inside?, :resolve, :writable_path
  end
end
