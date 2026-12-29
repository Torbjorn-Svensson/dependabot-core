# typed: strong
# frozen_string_literal: true

require "excon"
require "dependabot/cargo/update_checker"
require "dependabot/update_checkers/version_filters"
require "dependabot/registry_client"
require "dependabot/cargo/package/package_details_fetcher"
require "dependabot/package/package_latest_version_finder"
require "sorbet-runtime"

module Dependabot
  module Cargo
    class UpdateChecker
      class LatestVersionFinder < Dependabot::Package::PackageLatestVersionFinder
        extend T::Sig

        # Use Cargo's resolved version as the upper bound and return permitted
        # candidates newest first so the checker can find the best fallback.
        sig { params(resolved: Gem::Version).returns(T::Array[Dependabot::Version]) }
        def permitted_versions_up_to(resolved)
          versions = permitted_versions.select { |version| version <= resolved }
          # Cargo's index may be ahead of the registry listing. Apply the same policy as a missing publication date.
          if !available_versions&.any? { |release| release.version == resolved } &&
             (wants_prerelease? || !resolved.prerelease?) &&
             ignore_requirements.none? { |requirement| requirement.satisfied_by?(resolved) }
            versions.unshift(version_class.new(resolved.to_s))
          end
          versions
        end

        # A configured cooldown only requires precise updates when it excludes
        # at least one non-yanked release.
        sig { returns(T::Boolean) }
        def cooldown_restricts_updates?
          available_versions&.any? { |release| !release.yanked? && in_cooldown_period?(release) } || false
        end

        # The registry's latest release can be on a different line than the one Cargo actually selects.
        sig { params(selected: T.nilable(Gem::Version)).void }
        def track_selected_cooldown(selected)
          dependency.metadata.delete(Dependabot::UpdateCheckers::CooldownCalculation::DATE_UNAVAILABLE_METADATA_KEY)
          current = dependency.numeric_version
          return unless selected && current && selected > current
          return if available_versions&.find { |release| release.version == selected }&.released_at

          Dependabot::UpdateCheckers::CooldownCalculation.mark_cooldown_date_unavailable(
            dependency, cooldown_days: cooldown_days_for(current, version_class.new(selected.to_s))
          )
        end

        sig do
          override.returns(T.nilable(Dependabot::Package::PackageDetails))
        end
        def package_details
          @package_details ||= Package::PackageDetailsFetcher.new(
            dependency: dependency,
            dependency_files: dependency_files,
            credentials: credentials
          ).fetch
        end

        sig do
          override.params(language_version: T.nilable(T.any(String, Dependabot::Version)))
                  .returns(T.nilable(Dependabot::Version))
        end
        def latest_version(language_version: nil)
          @latest_version ||= fetch_latest_version(language_version: language_version)
        end

        sig do
          override.params(language_version: T.nilable(T.any(String, Dependabot::Version)))
                  .returns(T.nilable(Dependabot::Version))
        end
        def lowest_security_fix_version(language_version: nil)
          @lowest_security_fix_version ||= fetch_lowest_security_fix_version(language_version: language_version)
        end

        protected

        sig { override.returns(T::Boolean) }
        def wants_prerelease?
          return true if dependency.numeric_version&.prerelease?

          dependency.requirements.any? do |req|
            reqs = (req.requirement_string || "").split(",").map(&:strip)
            reqs.any? { |r| r.match?(/[A-Za-z]/) }
          end
        end

        sig { override.returns(T::Boolean) }
        def cooldown_enabled?
          true
        end

        private

        sig { returns(T::Array[Dependabot::Version]) }
        def permitted_versions
          @permitted_versions ||= T.let(
            filtered_latest_releases(language_version: nil).map(&:version).sort.reverse,
            T.nilable(T::Array[Dependabot::Version])
          )
        end

        # Share filtered releases between latest version lookup and fallback
        # selection without caching language-specific results.
        sig do
          override.params(language_version: T.nilable(T.any(String, Dependabot::Version)))
                  .returns(T::Array[Dependabot::Package::PackageRelease])
        end
        def filtered_latest_releases(language_version:)
          return super if language_version

          @filtered_latest_releases ||= T.let(super, T.nilable(T::Array[Dependabot::Package::PackageRelease]))
        end

        sig { returns(Dependabot::Dependency) }
        attr_reader :dependency

        sig { returns(T::Array[Dependabot::DependencyFile]) }
        attr_reader :dependency_files

        sig { returns(T::Array[Dependabot::Credential]) }
        attr_reader :credentials

        sig { returns(T::Array[String]) }
        attr_reader :ignored_versions

        sig { returns(T::Array[Dependabot::SecurityAdvisory]) }
        attr_reader :security_advisories

        sig do
          override.params(releases: T::Array[Dependabot::Package::PackageRelease])
                  .returns(T::Array[Dependabot::Package::PackageRelease])
        end
        def apply_post_fetch_lowest_security_fix_versions_filter(releases)
          filter_prerelease_versions(releases)
        end
      end
    end
  end
end
