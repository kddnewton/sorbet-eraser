# frozen_string_literal: true

require "fileutils"
require "optparse"

module Sorbet
  module Eraser
    # Erases files in place or writes them to the specified output paths.
    class CLI
      class Options
        # Default mapping that maps a filepath to itself. Used when no explicit
        # mapping is provided.
        class DefaultMapping
          def map(inputs)
            inputs
          end
        end

        # Maps pattern with make-like syntax, as in:
        #
        #     src/%.rb=build/%.erased.rb
        #
        class SubstMapping
          def initialize(mapping)
            matcher, replace =
              mapping.split("=", 2).map do |branch|
                raise ArgumentError, "Invalid mapping: #{branch}" if branch.count("%") != 1
                branch
              end

            matcher_left, matcher_right = matcher.split("%", 2)
            @matcher = %r{\A#{Regexp.escape(matcher_left)}(.+)#{Regexp.escape(matcher_right)}\z}
            @prefix, @suffix = replace.split("%", 2)
          end

          def map(inputs)
            inputs.map do |value|
              match = @matcher.match(value)
              raise ArgumentError, "Input #{value.inspect} does not match #{@matcher.inspect}" unless match
              "#{@prefix}#{match[1]}#{@suffix}"
            end
          end
        end

        # Maps a filepath to a fixed value, ignoring the original filepath.
        class ValueMapping
          def initialize(mapping)
            @mapping = mapping
          end

          def map(inputs)
            raise ArgumentError, "A fixed output requires exactly one input file" unless inputs.size == 1
            [@mapping]
          end
        end

        def initialize
          @verify = false
          @mapping = DefaultMapping.new
        end

        #----------------------------------------------------------------------#

        def verify!
          @verify = true
        end

        def output(mapping)
          @mapping =
            if mapping.include?("=")
              SubstMapping.new(mapping)
            else
              ValueMapping.new(mapping)
            end
        end

        #----------------------------------------------------------------------#

        def verify?
          @verify
        end

        def map(inputs)
          @mapping.map(inputs)
        end
      end

      POOL_SIZE = 4

      attr_reader :options, :filepaths

      def initialize(options, filepaths)
        @options = options
        @filepaths = filepaths
      end

      def start
        queue = Queue.new(pairs(filepaths))
        queue.close

        workers =
          POOL_SIZE.times.map do
            Thread.new do
              success = true
              while (pair = queue.pop)
                success &= process(pair)
              end
              success
            end
          end

        workers.map(&:value).all?
      end

      def self.start(argv)
        options = Options.new

        OptionParser
          .new do |opts|
            opts.banner = "Usage: sorbet-eraser [options] FILES"
            opts.on("--verify") { options.verify! }
            opts.on("-oOUTPUT", "--output=OUTPUT") { |value| options.output(value) }
            opts.on("-h", "--help") { puts opts; return true }
          end
          .parse!(argv)

        filepaths = Set.new
        argv.each do |pattern|
          matches = Dir.glob(pattern)
          raise ArgumentError, "No input matches #{pattern.inspect}" if matches.empty?
          matches.each { |match| filepaths << match }
        end

        new(options, filepaths).start
      rescue OptionParser::ParseError, ArgumentError, SystemCallError => error
        warn(error.message)
        false
      end

      private

      def pairs(inputs)
        outputs = @options.map(inputs)
        outputs
          .map { |output| File.dirname(output) }
          .uniq
          .each { |dirname| FileUtils.mkdir_p(dirname) }

        identities = inputs.group_by { |filepath| identity(filepath) }
        mapping = {}

        inputs.zip(outputs).each do |input, output|
          id = identity(output)
          if identities.key?(id) && identities.fetch(id) != [input]
            raise ArgumentError, "Output #{output.inspect} for #{input.inspect} overlaps another input"
          end
          if mapping.key?(id)
            raise ArgumentError, "Inputs #{mapping[id].inspect} and #{input.inspect} both map to #{output.inspect}"
          end
          mapping[id] = input
        end
      end

      def identity(filepath)
        stat = File.stat(filepath)
        [stat.dev, stat.ino]
      rescue Errno::ENOENT
        File.realdirpath(filepath)
      end

      def process((input, output))
        contents = Eraser.erase_file(input)

        if options.verify? && !Prism.parse_success?(contents, version: "current")
          warn("Internal error while parsing #{input}")
          false
        else
          File.write(output, contents)
          true
        end
      rescue => error
        warn("Could not erase #{input.inspect} to #{output.inspect}: #{error.message}")
        false
      end
    end
  end
end
