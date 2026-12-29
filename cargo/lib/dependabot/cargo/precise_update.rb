# typed: strict
# frozen_string_literal: true

require "dependabot/cargo/helpers"
require "dependabot/dependency"

module Dependabot
  module Cargo
    class PreciseUpdate
      extend T::Sig

      Package = T.type_alias { T::Hash[String, T.anything] }
      Release = T.type_alias { [String, String] }
      Consumers = T.type_alias { T::Hash[String, T::Array[Release]] }
      Graph = T.type_alias { T::Hash[[String, T.nilable(String)], Consumers] }
      Transitions = T.type_alias { T::Hash[[String, String, T.nilable(String)], String] }
      Sources = T.type_alias { T::Hash[[String, String], T::Array[String]] }

      sig do
        params(
          dependency: Dependabot::Dependency,
          previous: String,
          target: String,
          updates: T::Array[Dependabot::Dependency]
        ).void
      end
      def initialize(dependency:, previous:, target:, updates: [])
        @name = T.let(dependency.name, String)
        @source = T.let(dependency.metadata_string(:cargo_package_source), T.nilable(String))
        @previous = previous
        @target = target
        @updates = updates
      end

      # At least one consumer must move to the target. Others may stay on the
      # previous line, but a grouped update must not move them past the target.
      sig { params(original: String, updated: String).returns(T::Boolean) }
      def applied?(original, updated)
        packages = Helpers.lockfile_packages(original)
        sources = original_sources(packages)
        source = @source || unique_source(sources, @name, @previous)
        return false unless source

        transitions = requested_transitions(sources)
        transitions[[@name, @previous, source]] = @target
        before = graph(packages)
        after = graph(Helpers.lockfile_packages(updated))
        linked = with_updated_git_pins(before, after, transitions)
        moved_to_target?(before, linked, source, transitions)
      end

      private

      # Path dependencies inside a Git repository move with the pinned crate.
      # Match each crate by name at the same pair of sources and revisions.
      sig { params(before: Graph, after: Graph, transitions: Transitions).returns(Graph) }
      def with_updated_git_pins(before, after, transitions)
        linked = after.dup
        each_updated_git_pin(before, after) do |old_source, previous, new_source, revision|
          before.each do |(name, source), versions|
            next unless source == old_source && versions.key?(previous)

            identity = [name, old_source]
            replacement = [name, new_source]
            next if after.fetch(identity, {}).key?(previous) && before.fetch(replacement, {}).key?(revision)

            edges = after[replacement]&.[](revision)
            next unless edges

            transitions[[name, previous, old_source]] = revision
            linked[identity] = linked.fetch(identity, {}).merge(revision => edges)
          end
        end
        linked
      end

      # Only link explicitly requested pin changes confirmed by the original
      # and updated lockfiles, so unrelated refs of the same repository
      # remain independent.
      sig do
        params(
          before: Graph,
          after: Graph,
          block: T.proc.params(old_source: String, previous: String, new_source: String, revision: String).void
        ).void
      end
      def each_updated_git_pin(before, after, &block)
        @updates.each do |update|
          previous = update.previous_version
          target = update.version
          next unless previous && target

          git_pin_sources(update).each do |old_source, new_source|
            next unless before.fetch([update.name, old_source], {}).key?(previous)

            revisions = after[[update.name, new_source]]
            next unless revisions

            # Cargo may resolve a moved tag to a different commit.
            revision = revisions.one? ? T.must(revisions.keys.first) : target
            next unless revisions.key?(revision)

            yield old_source, previous, new_source, revision
          end
        end
      end

      # The parser stores both tags and revisions as refs, but Cargo.lock
      # distinguishes between them. Generate both possible source identities.
      sig { params(update: Dependabot::Dependency).returns(T::Hash[String, String]) }
      def git_pin_sources(update)
        sources = T.let({}, T::Hash[String, String])
        kinds = %w(tag rev)
        update.requirements.each do |requirement|
          next unless requirement.source_string("type") == "git"

          url = requirement.source_string("url")
          pin = requirement.source_string("ref")
          next unless url && pin

          old_pin = previous_git_pin(update, requirement, url)
          next unless old_pin && old_pin != pin

          kinds.each do |kind|
            sources["git+#{url}?#{kind}=#{old_pin}"] = "git+#{url}?#{kind}=#{pin}"
          end
        end
        sources
      end

      sig do
        params(update: Dependabot::Dependency, requirement: Dependabot::DependencyRequirement, url: String)
          .returns(T.nilable(String))
      end
      def previous_git_pin(update, requirement, url)
        previous = update.previous_requirements&.find do |old|
          old.file == requirement.file && old.source_string("type") == "git" && old.source_string("url") == url
        end
        previous&.source_string("ref")
      end

      # A grouped update can change both consumers and other locked versions
      # of the same crate. Track the requested transitions to distinguish
      # these changes from unexpected resolutions.
      sig { params(sources: Sources).returns(Transitions) }
      def requested_transitions(sources)
        transitions = T.let({}, Transitions)
        @updates.each do |update|
          previous = update.previous_version
          target = update.version
          next unless previous && target && previous != target

          source = update.metadata_string(:cargo_package_source) || unique_source(sources, update.name, previous)
          transitions[[update.name, previous, source]] = target if source
        end
        transitions
      end

      # Check every consumer of the previous version. A successful transition
      # for one consumer must not mask a conflicting update for another.
      sig { params(original: Graph, after: Graph, source: String, transitions: Transitions).returns(T::Boolean) }
      def moved_to_target?(original, after, source, transitions)
        previous = T.let([@previous, source], Release)
        target = T.let([@target, source], Release)
        moved = T.let(false, T::Boolean)
        original.each do |(name, consumer_source), before|
          current = after[[name, consumer_source]]
          next unless current

          before.each do |version, versions|
            next unless versions.include?(previous)

            requested = transitions[[name, version, consumer_source]]
            consumers = resolve_consumers(before, current, version, requested)
            return false unless consumers

            consumers.each do |resolved|
              return false unless permitted_changes?(versions, resolved, transitions)

              moved = true if resolved.include?(target) && !resolved.include?(previous)
            end
          end
        end
        moved
      end

      # A consumer can depend on multiple lines of the same crate. Only allow
      # sibling targets for lines this consumer actually replaced in the batch.
      sig { params(before: T::Array[Release], after: T::Array[Release], transitions: Transitions).returns(T::Boolean) }
      def permitted_changes?(before, after, transitions)
        added = after - before
        (before - after).each do |version, source|
          target = transitions[[@name, version, source]]
          added.delete([target, source]) if target
        end
        added.empty?
      end

      # Git consumers keep the repository and ref as their source, but use
      # the resolved revision as their version, just like the Cargo parser.
      sig { params(package: Package).returns([String, String, T.nilable(String)]) }
      def consumer_identity(package)
        name = T.cast(package.fetch("name"), String)
        source = T.cast(package["source"], T.nilable(String))
        if source&.start_with?("git+")
          repository, separator, revision = source.rpartition("#")
          return [name, revision, repository] unless separator.empty?
        end

        [name, T.cast(package.fetch("version"), String), source]
      end

      # Single-version dependencies do not carry cargo_package_source metadata.
      sig { params(packages: T::Array[Package]).returns(Sources) }
      def original_sources(packages)
        sources = T.let({}, Sources)
        packages.each do |package|
          name, version, source = consumer_identity(package)
          next unless source

          (sources[[name, version]] ||= []) << source
        end
        sources
      end

      sig { params(sources: Sources, name: String, version: String).returns(T.nilable(String)) }
      def unique_source(sources, name, version)
        matches = sources.fetch([name, version], [])
        matches.first if matches.one?
      end

      # Without an explicit update, distinguish a removed consumer (no edges)
      # from an ambiguous replacement (nil), which must fail validation.
      sig do
        params(before: Consumers, after: Consumers, version: String, requested: T.nilable(String))
          .returns(T.nilable(T::Array[T::Array[Release]]))
      end
      def resolve_consumers(before, after, version, requested)
        # An already coexisting parent is not evidence of a split if both remain.
        matches = T.let([], T::Array[T::Array[Release]])
        matches << after.fetch(version) if after.key?(version)
        if requested && after.key?(requested) && (matches.empty? || !before.key?(requested))
          matches << after.fetch(requested)
        end
        return matches if matches.any?

        added = after.keys - before.keys
        return [] if added.empty?
        return unless (before.keys - after.keys).one?

        [after.fetch(T.must(added.first))] if added.one?
      end

      # Map each consumer to the releases of the target crate it references.
      # Keep consumers with no matching references so we can distinguish a
      # removed dependency from a removed consumer.
      sig { params(packages: T::Array[Package]).returns(Graph) }
      def graph(packages)
        references = reference_versions(packages)
        result = T.let({}, Graph)
        packages.each do |package|
          name, version, source = consumer_identity(package)
          dependencies = T.cast(package.fetch("dependencies", []), T::Array[String])
          consumers = result[[name, source]] ||= {}
          consumers[version] = dependencies.filter_map { |ref| references[ref] }
        end
        result
      end

      # Cargo omits the source and then the version whenever the shorter
      # reference uniquely identifies a package in that particular lockfile.
      sig { params(packages: T::Array[Package]).returns(T::Hash[String, Release]) }
      def reference_versions(packages)
        matches = packages.select { |package| T.cast(package.fetch("name"), String) == @name }
        references = T.let({}, T::Hash[String, Release])
        matches.each do |package|
          source = T.cast(package["source"], T.nilable(String))
          next unless source && !source.start_with?("git+")

          version = T.cast(package.fetch("version"), String)
          release = T.let([version, source], Release)
          references[@name] = release if matches.one?
          references["#{@name} #{version}"] = release
          references["#{@name} #{version} (#{source})"] = release
        end
        references
      end
    end
  end
end
