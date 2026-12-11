# typed: false
# frozen_string_literal: true

# Includers define `available_updates`, mapping a locked version to the version it updates to.
RSpec.shared_context "with a Cargo dependency locked at multiple versions" do
  let(:locked_versions) do
    %w(1.0.109 2.0.119 3.0.9).map do |version|
      Dependabot::Dependency.new(name: "syn", version: version, requirements: [], package_manager: "cargo")
    end
  end
  let(:dependency) do
    Dependabot::Dependency.new(
      name: "syn",
      version: "1.0.109",
      requirements: [],
      package_manager: "cargo",
      metadata: { all_versions: locked_versions }
    )
  end
  let(:updated_locked_versions) do
    available_updates.map do |previous_version, version|
      Dependabot::Dependency.new(
        name: "syn",
        version: version,
        previous_version: previous_version,
        requirements: [],
        previous_requirements: [],
        package_manager: "cargo"
      )
    end
  end
  let(:stub_update_checker) do
    instance_double(
      Dependabot::UpdateCheckers::Base,
      dependency: dependency,
      latest_version: Gem::Version.new(updated_locked_versions.last.version),
      up_to_date?: false,
      requirements_unlocked_or_can_be?: true,
      can_update?: true,
      updated_dependencies: updated_locked_versions
    )
  end
  # The updater image only carries one ecosystem gem, so stand in for Cargo's comma-separated requirements.
  let(:cargo_requirement_class) do
    Class.new(Dependabot::Requirement) do
      def self.requirements_array(requirement_string)
        [new(*requirement_string.split(",").map(&:strip))]
      end
    end
  end
  let(:allow_major_and_minor_job_definition) do
    job_definition_fixture("bundler/version_updates/pull_request_simple").tap do |definition|
      definition["job"]["allowed-updates"] = [
        { "dependency-name" => "*", "update-types" => ["version-update:semver-major", "version-update:semver-minor"] }
      ]
    end
  end
  let(:ignore_patch_job_definition) do
    job_definition_fixture("bundler/version_updates/pull_request_simple").tap do |definition|
      definition["job"]["ignore-conditions"] = [
        { "dependency-name" => "*", "update-types" => ["version-update:semver-patch"] }
      ]
    end
  end

  before do
    allow(Dependabot::Utils).to receive(:version_class_for_package_manager).and_call_original
    allow(Dependabot::Utils).to receive(:version_class_for_package_manager)
      .with("cargo").and_return(Dependabot::Version)
    allow(Dependabot::Utils).to receive(:requirement_class_for_package_manager).and_call_original
    allow(Dependabot::Utils).to receive(:requirement_class_for_package_manager)
      .with("cargo").and_return(cargo_requirement_class)
  end
end
