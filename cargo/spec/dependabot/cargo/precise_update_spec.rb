# typed: strict
# frozen_string_literal: true

require "spec_helper"
require "dependabot/cargo/precise_update"

RSpec.describe Dependabot::Cargo::PreciseUpdate do
  extend T::Sig

  sig { params(name: String, previous: String, target: String, source: String).returns(Dependabot::Dependency) }
  def update(name, previous, target, source: "registry+https://example.com")
    Dependabot::Dependency.new(
      name: name,
      previous_version: previous,
      version: target,
      requirements: [],
      previous_requirements: [],
      package_manager: "cargo",
      metadata: { cargo_package_source: source }
    )
  end

  sig { params(consumers: T::Hash[String, T::Array[String]]).returns(String) }
  def lockfile(consumers)
    source = "registry+https://example.com"
    packages = consumers.map do |identity, versions|
      name, version, consumer_source = identity.split
      { "name" => name, "version" => version, "source" => consumer_source || source,
        "dependencies" => versions.map { |v| "widget #{v}" } }
    end
    releases = consumers.values.flatten.uniq.map do |version|
      { "name" => "widget", "version" => version, "source" => source }
    end
    TomlRB.dump("package" => packages + releases)
  end

  sig { params(original: String, updated: String, updates: Dependabot::Dependency).returns(T::Boolean) }
  def applied?(original, updated, *updates)
    described_class.new(
      dependency: update("widget", "1.0.0", "1.0.1"),
      previous: "1.0.0",
      target: "1.0.1",
      updates: updates
    ).applied?(original, updated)
  end

  it "requires consolidation onto the target when a consumer already uses both versions" do
    original = lockfile("app 1.0.0" => %w(1.0.0 1.0.1))

    expect(applied?(original, lockfile("app 1.0.0" => ["1.0.1"]))).to be(true)
    expect(applied?(original, original)).to be(false)
    expect(applied?(original, lockfile("app 1.0.0" => %w(1.0.1 3.0.0)))).to be(false)
  end

  it "tracks different versions of the same consumer independently" do
    original = lockfile("app 1.0.0" => ["1.0.0"], "app 2.0.0" => ["1.0.0"])
    moved = lockfile("app 1.0.0" => ["1.0.1"], "app 2.0.0" => ["1.0.0"])
    conflicting = lockfile("app 1.0.0" => ["1.0.1"], "app 2.0.0" => ["3.0.0"])

    expect(applied?(original, moved)).to be(true)
    expect(applied?(moved, conflicting)).to be(false)
  end

  it "rejects a target introduced only by an unrelated consumer" do
    original = lockfile("app 1.0.0" => ["1.0.0"], "other 1.0.0" => ["3.0.0"])
    updated = lockfile("app 1.0.0" => ["3.0.0"], "other 1.0.0" => ["1.0.1"])

    expect(applied?(original, updated)).to be(false)
  end

  it "rejects a consumer gaining both the target and an unexpected version" do
    original = lockfile("app 1.0.0" => ["1.0.0"])
    updated = lockfile("app 1.0.0" => %w(1.0.1 3.0.0))

    expect(applied?(original, updated)).to be(false)
  end

  it "only permits a second movement for the requested source and previous line" do
    original = lockfile("app 1.0.0" => %w(1.0.0 2.0.0))
    updated = lockfile("app 1.0.0" => %w(1.0.1 2.0.1))
    sibling = update("widget", "2.0.0", "2.0.1")
    other = update("widget", "2.0.0", "2.0.1", source: "registry+https://other.example")

    expect(applied?(original, updated, sibling)).to be(true)
    expect(applied?(original, updated, other)).to be(false)
    expect(applied?(original, updated, update("widget", "2.0.2", "2.0.1"))).to be(false)
    expect(applied?(original, updated)).to be(false)
  end

  it "does not authorize a sibling's target for an unrelated consumer" do
    original = lockfile("app 1.0.0" => ["1.0.0"], "other 1.0.0" => ["2.0.0"])
    updated = lockfile("app 1.0.0" => %w(1.0.1 2.0.1), "other 1.0.0" => ["2.0.1"])

    expect(applied?(original, updated, update("widget", "2.0.0", "2.0.1"))).to be(false)
  end

  it "uses requested consumer replacements even when both versions change" do
    original = lockfile("parent 1.0.0" => ["1.0.0"], "parent 2.0.0" => ["1.0.0"])
    updated = lockfile("parent 1.1.0" => ["1.0.1"], "parent 2.1.0" => ["1.0.1"])
    batch = [update("parent", "1.0.0", "1.1.0"), update("parent", "2.0.0", "2.1.0")]

    expect(applied?(original, updated, *batch)).to be(true)
  end

  it "does not let an unchanged consumer mask conflicting replacements" do
    original = lockfile("parent 1.0.0" => ["1.0.0"], "parent 2.0.0" => ["1.0.0"], "keeper 1.0.0" => ["1.0.0"])
    updated = lockfile("parent 1.1.0" => ["3.0.0"], "parent 2.1.0" => ["3.0.0"], "keeper 1.0.0" => ["1.0.1"])
    batch = [update("parent", "1.0.0", "1.1.0"), update("parent", "2.0.0", "2.1.0")]

    expect(applied?(original, updated, *batch)).to be(false)
    expect(applied?(original, updated)).to be(false)
  end

  it "checks both the retained consumer and its requested replacement" do
    original = lockfile("parent 1.0.0" => ["1.0.0"])
    parent = update("parent", "1.0.0", "1.1.0")
    retained = lockfile("parent 1.0.0" => ["1.0.0"], "parent 1.1.0" => ["1.0.1"])
    conflicting = lockfile("parent 1.0.0" => ["3.0.0"], "parent 1.1.0" => ["1.0.1"])

    expect(applied?(original, retained, parent)).to be(true)
    expect(applied?(original, conflicting, parent)).to be(false)
    expect(applied?(retained, retained, parent)).to be(false)
  end

  it "allows a consumer to disappear while a remaining consumer moves to the target" do
    original = lockfile("parent 1.0.0" => ["1.0.0"], "keeper 1.0.0" => ["1.0.0"])
    updated = lockfile("keeper 1.0.0" => ["1.0.1"])

    expect(applied?(original, updated)).to be(true)
  end
end
