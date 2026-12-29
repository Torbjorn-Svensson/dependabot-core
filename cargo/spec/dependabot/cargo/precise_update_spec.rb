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

  it "tracks a Git consumer across revisions even when its package version changes" do
    source = "git+https://example.com/parent?branch=main"
    original = lockfile("parent 1.0.0 #{source}#aaaaaaa" => ["1.0.0"])
    updated = lockfile("parent 1.1.0 #{source}#bbbbbbb" => ["1.0.1"])

    expect(applied?(original, updated)).to be(true)
  end

  context "when the batch changes a Git pin" do
    sig { params(prefix: String).returns(Dependabot::Dependency) }
    def parent(prefix = "")
      source = { type: "git", url: "https://example.com/parent" }
      requirement = { file: "Cargo.toml", requirement: nil, groups: ["dependencies"] }
      Dependabot::Dependency.new(
        name: "parent",
        previous_version: "aaaaaaa",
        version: "bbbbbbb",
        previous_requirements: [requirement.merge(source: source.merge(ref: "#{prefix}v1"))],
        requirements: [requirement.merge(source: source.merge(ref: "#{prefix}v2"))],
        package_manager: "cargo"
      )
    end

    context "with a nested crate from the pinned repository" do
      sig { params(pin: String, version: String, keeper: T.nilable(String)).returns(String) }
      def nested_lockfile(pin, version, keeper: nil)
        source = "git+https://example.com/parent?tag=#{pin}"
        crates = { "parent 1.0.0 #{source}" => [], "inner 1.0.0 #{source}" => [version] }
        crates["keeper 1.0.0"] = [keeper] if keeper
        lockfile(crates)
      end

      it "tracks the nested crate only at the revision resolved for the parent" do
        original = nested_lockfile("v1#aaaaaaa", "1.0.0")
        updated = nested_lockfile("v2#bbbbbbb", "1.0.1")

        expect(applied?(original, updated, parent)).to be(true)
        expect(applied?(original, updated.gsub("bbbbbbb", "ccccccc"), parent)).to be(true)
        expect(applied?(original, updated.sub("inner", "other"), parent)).to be(false)
        expect(applied?(original, updated.sub("bbbbbbb", "ccccccc"), parent)).to be(false)
      end

      it "rejects a conflicting nested crate even if another consumer moves to the target" do
        original = nested_lockfile("v1#aaaaaaa", "1.0.0", keeper: "1.0.0")
        updated = nested_lockfile("v2#bbbbbbb", "3.0.0", keeper: "1.0.1")

        expect(applied?(original, updated, parent)).to be(false)
      end

      it "does not count unchanged nested crates at coexisting pins as a movement" do
        old_source = "git+https://example.com/parent?tag=v1#aaaaaaa"
        new_source = "git+https://example.com/parent?tag=v2#bbbbbbb"
        both = { "inner 1.0.0 #{old_source}" => ["1.0.0"], "inner 1.0.0 #{new_source}" => ["1.0.1"] }
        original = lockfile(both.merge("parent 1.0.0 #{old_source}" => []))
        updated = lockfile(both.merge("parent 2.0.0 #{new_source}" => []))

        expect(applied?(original, updated, parent)).to be(false)
      end
    end

    it "tracks the same pin across lockfile formats without decoding twice" do
      pinned_parent = parent("release+build/")
      source = "git+https://example.com/parent?tag="
      original = "version = 3\n" + lockfile("parent 1.0.0 #{source}release+build/v1#aaaaaaa" => ["1.0.0"])
      updated = "version = 4\n" + lockfile("parent 2.0.0 #{source}release%2Bbuild%2Fv2#bbbbbbb" => ["1.0.1"])

      expect(applied?(original, updated, pinned_parent)).to be(true)
      expect(applied?(original, updated.gsub("%2F", "%252F"), pinned_parent)).to be(false)
    end

    it "tracks only explicitly requested tag and rev transitions" do
      %w(tag rev).each do |kind|
        source = "git+https://example.com/parent?#{kind}"
        original = lockfile("parent 1.0.0 #{source}=v1#aaaaaaa" => ["1.0.0"])
        updated = lockfile("parent 2.0.0 #{source}=v2#bbbbbbb" => ["1.0.1"])

        expect(applied?(original, updated, parent)).to be(true)
        expect(applied?(original, updated)).to be(false)
        expect(applied?(original, updated.sub("=v2", "=v3"), parent)).to be(false)
        expect(applied?(original, updated.sub("/parent?", "/fork?"), parent)).to be(false)
      end
    end

    it "rejects conflicting plain and escaped pins even when another consumer moves to the target" do
      { "" => "", "release+build/" => "release%2Bbuild%2F" }.each do |prefix, encoded|
        source = "git+https://example.com/parent?tag=#{encoded}"
        original = lockfile("parent 1.0.0 #{source}v1#aaaaaaa" => ["1.0.0"], "keeper 1.0.0" => ["1.0.0"])
        updated = lockfile("parent 2.0.0 #{source}v2#bbbbbbb" => ["3.0.0"], "keeper 1.0.0" => ["1.0.1"])

        moved = updated.sub("bbbbbbb", "ccccccc")
        expect(applied?("version = 4\n#{original}", "version = 4\n#{updated}", parent(prefix))).to be(false)
        expect(applied?("version = 4\n#{original}", "version = 4\n#{moved}", parent(prefix))).to be(false)
      end
    end
  end

  it "does not let another consumer mask a conflicting Git revision update" do
    source = "git+https://example.com/parent?branch=main"
    original = lockfile("parent 1.0.0 #{source}#aaaaaaa" => ["1.0.0"], "keeper 1.0.0" => ["1.0.0"])
    updated = lockfile("parent 1.0.0 #{source}#bbbbbbb" => ["3.0.0"], "keeper 1.0.0" => ["1.0.1"])

    expect(applied?(original, updated)).to be(false)
  end

  it "does not conflate Git consumers on different branches, repositories or coexisting revisions" do
    source = "git+https://example.com/parent?branch=main"
    original = lockfile("parent 1.0.0 #{source}#aaaaaaa" => ["1.0.0"])
    other_branch = lockfile("parent 1.0.0 #{source.sub('main', 'other')}#bbbbbbb" => ["1.0.1"])
    other_repo = lockfile("parent 1.0.0 #{source.sub('parent', 'fork')}#bbbbbbb" => ["1.0.1"])
    both = lockfile("parent 1.0.0 #{source}#aaaaaaa" => ["1.0.0"], "parent 1.0.0 #{source}#bbbbbbb" => ["1.0.1"])

    expect(applied?(original, other_branch)).to be(false)
    expect(applied?(original, other_repo)).to be(false)
    expect(applied?(original, both)).to be(false)
  end
end
