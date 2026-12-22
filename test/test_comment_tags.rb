# frozen_string_literal: true

require_relative "test_helper"

# A chip added to a card after assignment (cli:claude, a model, an effort) must count on
# the next comment. Fizzy sends no tag webhook and a comment's payload has no usable tags,
# so the comment handler reads the card (stowzilla/brainiac-fizzy, posh-nosh card 2100).
class TestCommentTags < Minitest::Test
  PROJECT = { "repo_path" => "/tmp/test-repo" }.freeze

  def with_run_cmd_result(result)
    original = method(:run_cmd)
    calls = []
    Object.define_method(:run_cmd) do |*args, **_kwargs|
      calls << args
      result
    end
    yield calls
  ensure
    Object.define_method(:run_cmd, original)
  end

  def test_comment_reads_the_cards_current_tags
    json = { "data" => { "tags" => %w[cli:claude effort-max fable] } }.to_json
    with_run_cmd_result(json) do |calls|
      tags, live = comment_card_tags({ "card" => { "tags" => [] } }, { "number" => 2100 }, PROJECT, "Galen")

      assert_equal %w[cli:claude effort-max fable], tags
      assert live
      assert_equal [%w[fizzy card show 2100]], calls
    end
  end

  def test_comment_falls_back_to_payload_tags_when_the_card_cannot_be_read
    with_run_cmd_result("") do
      tags, live = comment_card_tags({ "card" => { "tags" => %w[opus] } }, { "number" => 2100 }, PROJECT, "Galen")

      assert_equal %w[opus], tags
      refute live
    end
  end

  def test_comment_uses_the_payloads_card_number_before_the_card_is_mapped
    json = { "data" => { "tags" => %w[cli:grok] } }.to_json
    with_run_cmd_result(json) do |calls|
      tags, = comment_card_tags({ "card" => { "number" => 77 } }, nil, PROJECT, "Galen")

      assert_equal %w[cli:grok], tags
      assert_equal [%w[fizzy card show 77]], calls
    end
  end

  def test_crash_clears_the_comment_cooldown
    Object.const_set(:LAST_COMMENT_TIMES, {}) unless defined?(LAST_COMMENT_TIMES)
    LAST_COMMENT_TIMES["card-2100-galen"] = Time.now
    LAST_COMMENT_TIMES["card-2101-galen"] = Time.now

    Brainiac::Plugins::Fizzy::Helpers.clear_comment_cooldown(2100, "Galen")

    refute LAST_COMMENT_TIMES.key?("card-2100-galen")
    assert LAST_COMMENT_TIMES.key?("card-2101-galen")
  ensure
    LAST_COMMENT_TIMES.clear
  end
end
