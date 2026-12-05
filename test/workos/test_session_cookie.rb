# frozen_string_literal: true

# @oagen-ignore-file
require "test_helper"
require "digest"
require "json"

class SessionCookieTest < Minitest::Test
  SessionCookie = WorkOS::SessionCookie

  PASSWORD = "very-long-cookie-password-secret"
  LARGE = 1_000_000

  # The fixture file has one case on each line.
  #
  # - `fn` is `split`, `join`, `names` or `scenario`.
  # - `in` has the arguments. If `in` has no `max_cookie_size`, the test does
  #   not give that argument. A `max_cookie_size` of `null` is the argument
  #   `nil`.
  # - `expect` is the result. A case with `error` must raise `ArgumentError`.
  # - A cookie value is a String, or an object `{repeat, bytes, offset}`. The
  #   object is a text of `bytes` characters. Character `i` of the text is
  #   character `(offset + i) % repeat.length` of `repeat`.
  # - `in.container` selects the object that holds the names or the cookies:
  #   a Set (`ruby_set`), an object that has only `[]` (`index_object`), or an
  #   object that has no `[]` (`ruby_object`).
  # - A `scenario` case starts with the request cookies `scenario.jar`. The
  #   method `run_scenario` has the steps.
  CASES = JSON.parse(File.read(File.join(FixtureHelper::FIXTURES_DIR, "session_cookie_cases.json"))).fetch("cases").freeze

  NAME_CHARACTERS = [*"A".."Z", *"a".."z", *"0".."9", *"!#&'*+-.^_`|~".chars].freeze
  VALUE_CHARACTERS = ((0x21..0x7E).map(&:chr) - ['"', ",", ";", "\\"]).freeze
  BASE64_CHARACTERS = [*"A".."Z", *"a".."z", *"0".."9", "+", "/"].freeze

  # An object that has only the index operation.
  class IndexOnly
    def initialize(cookies)
      @cookies = cookies
    end

    def [](name)
      @cookies[name]
    end
  end

  # An object that uses the key as a method name.
  class MethodLookup
    def [](name)
      public_send(name)
    end
  end

  # An object like the cookie jar of Rails: it has `[]` and `to_hash`, and
  # `each` gives pairs.
  class Jar
    include Enumerable

    def initialize(cookies)
      @cookies = cookies
    end

    def [](name)
      @cookies[name.to_s]
    end

    def each(&block)
      @cookies.each(&block)
    end

    def to_hash
      @cookies.dup
    end
  end

  # An object that has `to_hash` and that is not an Enumerable.
  class Convertible
    def initialize(cookies)
      @cookies = cookies
    end

    def to_hash
      @cookies
    end
  end

  # --- The cases of the fixture file ----------------------------------------

  def test_the_fixture_file_has_each_case
    assert_equal 1327, CASES.length
    assert_equal({"split" => 642, "join" => 509, "names" => 134, "scenario" => 42}, CASES.map { |test_case| test_case["fn"] }.tally)
    assert_equal CASES.length, CASES.map { |test_case| test_case["id"] }.uniq.length
  end

  CASES.each do |test_case|
    define_method(:"test_case_#{test_case.fetch("id")}") do
      case test_case.fetch("fn")
      when "split" then run_split(test_case)
      when "join" then run_join(test_case)
      when "names" then run_names(test_case)
      when "scenario" then run_scenario(test_case)
      else flunk "The case has an unknown fn"
      end
    end
  end

  # --- Properties of split, join and names ----------------------------------
  #
  # Each property test uses a generator with a fixed seed.

  # - join gives the value again.
  # - Each cookie has a size of at most max_cookie_size, and the total size is
  #   at most max_total_size.
  # - A value that fits gives one cookie with the full value.
  def test_property_round_trip_and_sizes
    random = Random.new(4242)
    300.times do
      name = random_name(random)
      value = random_value(random, random.rand(1..1500))
      max_cookie_size = wire(name) + random.rand(34..400)

      result = split(name, value, [], LARGE, max_cookie_size)

      assert_equal value, join(name, result.cookies.to_h)
      result.cookies.each do |cookie_name, cookie_value|
        assert_operator size_of(cookie_name, cookie_value), :<=, max_cookie_size
      end
      if size_of(name, value) <= max_cookie_size
        assert_equal [[name, value]], result.cookies
      else
        assert_equal name, result.cookies.last.first
        assert_equal value, result.cookies[0...-1].map(&:last).join
      end

      # The largest max_total_size that refuses the value is the total size
      # minus 1.
      total = total_size_of(result.cookies)
      assert_equal result, split(name, value, [], total, max_cookie_size)
      assert_raises(ArgumentError) { split(name, value, [], total - 1, max_cookie_size) }
    end
  end

  # - join gives the new value, also when the stale cookies stay.
  # - After the deletion of stale_names, the session cookie names in the jar
  #   are exactly the names of the written cookies. Each other cookie does not
  #   change.
  # - After the deletion of the session cookie names, join gives nil.
  def test_property_earlier_cookies_do_not_change_the_result
    random = Random.new(1717)
    300.times do
      name = random_name(random)
      value = random_value(random, random.rand(1..900))
      max_cookie_size = wire(name) + random.rand(34..200)
      start = random_jar(random, name)

      result = split(name, value, start.keys, LARGE, max_cookie_size)
      written = result.cookies.to_h

      without_delete = start.merge(written)
      assert_equal value, join(name, without_delete)

      with_delete = start.except(*result.stale_names).merge(written)
      assert_equal value, join(name, with_delete)
      assert_equal written.keys.sort, with_delete.keys.select { |key| session_name?(name, key) }.sort
      assert_equal start.reject { |key, _| session_name?(name, key) }, with_delete.reject { |key, _| session_name?(name, key) }
      assert_equal written.keys.sort, names(name, with_delete.keys).sort

      [start, without_delete, with_delete].each do |jar|
        after_logout = jar.except(*names(name, jar.keys))
        assert_nil join(name, after_logout)
        assert_equal jar.reject { |key, _| session_name?(name, key) }, after_logout
      end
    end
  end

  # --- Hostile input --------------------------------------------------------

  def test_property_hostile_cookies_give_no_error_and_no_long_run_time
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_nil join("s", {"s" => marker(3, "abc"), "s_0" => "a", "s_2" => "c"})

    orphans = (0...10_000).to_h { |index| ["s_#{index}", "x"] }
    assert_nil join("s", orphans)
    assert_equal 10_000, names("s", orphans).length

    assert_nil join("s", {"s" => marker(999, "x"), "s_0" => "x"})
    assert_nil join("s", {"s" => "chunks-999-0123456789abcdef"})

    long_name = "n" * 100_000
    long_value = "v" * 1_000_000
    assert_equal long_value, join(long_name, {long_name => long_value})
    assert_equal long_value, join("s", {"s" => marker(2, long_value), "s_0" => long_value[0, 1], "s_1" => long_value[1..]})
    assert_nil join("s", {"s" => marker(2, long_value), "s_0" => long_value, "s_1" => long_value})
    assert_equal ["s"], names("s", ["s", "s_#{"9" * 100_000}x", long_name, "#{long_name}_0"])
    assert_equal ["s_#{"9" * 100_000}"], names("s", ["s_#{"9" * 100_000}"])

    [nil, 7, 1.5, true, false, ["x"], {"k" => "v"}, :abc, Object.new].each do |hostile|
      assert_nil join("s", {"s" => hostile})
      assert_nil join("s", {"s" => marker(1, "abc"), "s_0" => hostile})
    end

    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 10
  end

  # --- Chunk cookies with no head cookie ------------------------------------

  def test_property_chunk_cookies_with_no_head_cookie_give_nil
    assert_nil join("s", {"s_0" => "a", "s_1" => "b"})
    assert_nil join("s", {"s" => "", "s_0" => "a", "s_1" => "b"})
  end

  def test_property_a_plain_head_value_wins_over_old_chunk_cookies
    assert_equal "plain", join("s", {"s" => "plain", "s_0" => "a", "s_1" => "b"})
  end

  # --- A name with characters that are special in a regular expression ------

  def test_property_special_characters_in_a_name_are_plain_text
    value = "abcdefghijklmnopqrstuvwxyz0123456789"
    {
      "a.b" => %w[aXb aXb_0 a.b_x a.bb_0],
      "a*b" => %w[ab ab_0 aab_0 b_0],
      "a+b" => %w[ab ab_0 aab_0 aa+b_0],
      "^ab" => %w[ab ab_0 a^ab_0],
      "a|b" => %w[a a_0 b b_0 ab_0],
      ".*" => %w[s s_0 xy_0 ._0]
    }.each do |name, others|
      max_cookie_size = wire(name) + 34
      decoys = others.to_h { |other| [other, "decoy"] }
      session_names = [name, "#{name}_0", "#{name}_1", "#{name}_7"]

      assert_equal session_names, names(name, others + session_names)

      result = split(name, value, others + session_names, LARGE, max_cookie_size)
      assert_operator result.cookies.length, :>, 2
      assert_equal ["#{name}_7"], result.stale_names
      assert_equal value, join(name, decoys.merge(result.cookies.to_h))
      assert_nil join(name, decoys.merge(result.cookies.to_h).except(name))
    end
  end

  # --- The head cookie binds the chunk cookies ------------------------------

  def test_property_chunk_cookies_of_another_value_give_nil
    name = "s"
    old_value = "OLD-" * 20
    new_value = "NEW-" * 20
    old = split(name, old_value, [], LARGE, 40).cookies.to_h
    new = split(name, new_value, [], LARGE, 40).cookies.to_h
    assert_equal old.length, new.length
    assert_equal new_value, join(name, new)

    # The head cookie of the new session and the chunk cookies of the old one.
    assert_nil join(name, old.merge(name => new.fetch(name)))
    # The chunk cookies of the two sessions together.
    assert_nil join(name, new.merge("s_0" => old.fetch("s_0")))
    assert_nil join(name, old.merge("s_1" => new.fetch("s_1"), name => new.fetch(name)))
    # One chunk cookie with one different character.
    assert_nil join(name, new.merge("s_1" => new.fetch("s_1").sub("N", "M")))
    # A correct count with a tag that is not correct.
    count = new.length - 1
    assert_nil join(name, new.merge(name => "chunks-#{count}-0123456789abcdef"))
    assert_nil join(name, new.merge(name => marker(count, old_value)))
    # A correct tag with a count that is not correct.
    assert_nil join(name, new.merge(name => marker(count - 1, new_value)))
    assert_nil join(name, new.merge(name => marker(count + 1, new_value), "s_#{count}" => "x"))
  end

  def test_property_one_changed_character_gives_nil
    random = Random.new(99)
    100.times do
      name = random_name(random)
      value = random_value(random, random.rand(200..600))
      jar = split(name, value, [], LARGE, wire(name) + 60).cookies.to_h
      chunk_name = jar.keys.reject { |key| key == name }.sample(random: random)
      chunk = jar.fetch(chunk_name).dup
      position = random.rand(chunk.length)
      chunk[position] = (chunk[position] == "A") ? "B" : "A"

      assert_nil join(name, jar.merge(chunk_name => chunk))
    end
  end

  # --- Strings that are not valid UTF-8 -------------------------------------

  def test_join_gives_a_plain_head_value_that_is_not_valid_utf8
    ["\xFF\xFE", "\xFF\xFE".b].each do |head|
      refute_predicate "\xFF\xFE", :valid_encoding?
      result = join("s", {"s" => head})

      assert_equal [0xFF, 0xFE], result.bytes
      assert_equal head.encoding, result.encoding
    end
  end

  def test_join_gives_nil_for_a_chunk_value_that_is_not_valid_utf8
    ["\xFF\xFE", "\xFF\xFE".b].each do |chunk|
      assert_nil join("s", {"s" => marker(1, chunk), "s_0" => chunk})
      assert_nil join("s", {"s" => "chunks-1-0123456789abcdef", "s_0" => chunk})
      assert_nil join("s", {"s" => marker(2, "a#{chunk}".b), "s_0" => "a", "s_1" => chunk})
    end
  end

  def test_join_gives_nil_for_bytes_that_are_not_a_utf8_form
    {
      "a surrogate" => "\xED\xA0\x80",
      "an overlong form" => "\xC0\x80",
      "a number above U+10FFFF" => "\xF4\x90\x80\x80",
      "a cut sequence" => "\xE2\x82"
    }.each do |label, bytes|
      [bytes, bytes.b].each do |chunk|
        assert_nil join("s", {"s" => marker(1, chunk), "s_0" => chunk}), label
        assert_nil join("s", {"s" => marker(2, "ab#{chunk}".b), "s_0" => "ab", "s_1" => chunk}), label
      end
    end
  end

  def test_join_reads_a_character_that_two_chunk_cookies_hold
    cookies = {"s" => "chunks-2-f0443a342c5ef547", "s_0" => "\xF0\x9F", "s_1" => "\x98\x80"}
    assert_equal "chunks-2-f0443a342c5ef547", marker(2, "\u{1F600}")

    result = join("s", cookies)

    assert_equal "\u{1F600}", result
    assert_equal Encoding::UTF_8, result.encoding
    assert_equal "\u{1F600}", join("s", cookies.transform_values(&:b))
  end

  def test_join_reads_chunk_values_of_two_encodings
    value = "café!"

    result = join("s", {"s" => marker(2, value), "s_0" => "caf\xC3".b, "s_1" => "\xA9!"})
    assert_equal value, result
    assert_equal Encoding::UTF_8, result.encoding

    # The bytes of a UTF-16 String are the content of the cookie.
    utf16 = "a".encode(Encoding::UTF_16LE)
    assert_equal "a\u0000b", join("s", {"s" => marker(2, "a\u0000b"), "s_0" => utf16, "s_1" => "b".b})

    # The byte E9 is a character in ISO-8859-1. It is not a UTF-8 form.
    latin1 = "é".encode(Encoding::ISO_8859_1)
    assert_nil join("s", {"s" => marker(2, "#{latin1.b}x".b), "s_0" => latin1, "s_1" => "x"})
  end

  def test_join_ignores_a_cookie_name_that_is_not_valid_utf8
    ["\xFF\xFE", "\xFF\xFE".b, "s\xFF", "s_0\xFF".b].each do |bad_name|
      cookies = {bad_name => "x", "s" => marker(2, "ab"), "s_0" => "a", "s_1" => "b"}
      assert_equal "ab", join("s", cookies)
      assert_equal "plain", join("s", {bad_name => "x", "s" => "plain"})
    end
  end

  def test_names_and_split_ignore_an_element_that_is_not_valid_utf8
    [["\xFF\xFE", "s_\xFF", "s_0\xFF", "s\xFF"], ["\xFF\xFE".b, "s_\xFF".b, "s_0\xFF".b, "s\xFF".b]].each do |bad_names|
      existing = ["s", *bad_names, "s_0"]

      assert_equal ["s", "s_0"], names("s", existing)
      result = split("s", "abc", existing, LARGE)
      assert_equal [["s", "abc"]], result.cookies
      assert_equal ["s_0"], result.stale_names
    end
  end

  def test_names_and_split_read_names_in_the_binary_encoding
    existing = ["s".b, "s_0".b, "s_1", "other".b]

    assert_equal ["s", "s_0", "s_1"], names("s", existing)
    assert_equal ["s_0", "s_1"], split("s", "abc", existing, LARGE).stale_names
    assert_equal ["s", "s_0"], names("s".b, ["s", "s_0", "s_x"])
    assert_equal "ab", join("s".b, {"s" => marker(2, "ab").b, "s_0" => "a".b, "s_1" => "b"})
  end

  def test_a_name_that_is_not_valid_utf8_raises_argument_error
    ["\xFF\xFE", "\xFF\xFE".b, "s\xFF", "s".encode(Encoding::UTF_16LE)].each do |bad_name|
      assert_raises(ArgumentError) { join(bad_name, {}) }
      assert_raises(ArgumentError) { names(bad_name, []) }
      assert_raises(ArgumentError) { split(bad_name, "abc", [], LARGE) }
    end
  end

  # --- Containers -----------------------------------------------------------

  def test_nil_is_not_a_container
    assert_raises(ArgumentError) { join("s", nil) }
    assert_raises(ArgumentError) { names("s", nil) }
    assert_raises(ArgumentError) { split("s", "abc", nil, LARGE) }
  end

  def test_join_refuses_an_object_that_is_not_the_cookies_of_a_request
    cookies = {"s" => "abc"}
    [
      nil, true, false, Object.new,
      "s=abc", [["s", "abc"]], :"s=abc",
      7, 7.5, 2**70, Rational(1, 2),
      ->(_name) { "abc" }, proc { "abc" }, cookies.method(:[])
    ].each do |container|
      assert_raises(ArgumentError, container.inspect) { join("s", container) }
    end
  end

  def test_names_and_split_refuse_an_object_that_does_not_hold_names
    [nil, true, 7, 1.5, "s", :s, Object.new, IndexOnly.new({"s" => "abc"})].each do |container|
      assert_raises(ArgumentError, container.inspect) { names("s", container) }
      assert_raises(ArgumentError, container.inspect) { split("s", "abc", container, LARGE) }
    end
    assert_raises(ArgumentError) { names("s", Convertible.new(nil)) }
  end

  def test_a_nil_element_and_a_nil_value_are_ignored
    assert_equal ["s", "s_0"], names("s", [nil, "s", nil, "s_0"])
    assert_equal ["s_0"], split("s", "abc", [nil, "s", nil, "s_0"], LARGE).stale_names
    assert_nil join("s", {"s" => nil})
    assert_nil join("s", {"s" => marker(2, "ab"), "s_0" => "a", "s_1" => nil})
  end

  def test_a_symbol_element_is_the_same_as_its_string
    assert_equal ["s", "s_0", "s_1"], names("s", [:s, "s", :s_0, "s_0", "s_1", :s_1, :other])
    assert_equal ["s", "s_0"], names("s", ["s", :s, "s_0", :s_0])
    assert(names("s", [:s, :s_0]).all?(String))

    result = split("s", "abc", [:s_0, "s_0", :s, :s_1, :theme], LARGE)
    assert_equal ["s_0", "s_1"], result.stale_names
    assert(result.stale_names.all?(String))
    assert_equal ["s", "s_0"], names("s", {s: "abc", s_0: "x", theme: "dark"})
  end

  def test_an_element_that_is_a_pair_raises_argument_error
    cookies = {"s" => "abc", "s_0" => "x"}

    assert_raises(ArgumentError) { names("s", cookies.to_a) }
    assert_raises(ArgumentError) { split("s", "abc", cookies.to_a, LARGE) }
    assert_raises(ArgumentError) { names("s", ["other", ["s_0"]]) }
    assert_raises(ArgumentError) { names("s", Jar.new(cookies).to_a) }
    assert_raises(ArgumentError) { names("s", cookies.each) }
  end

  def test_the_request_cookies_give_the_names
    cookies = {"theme" => "dark", "s_1" => "y", "s" => "OLD", "s_0" => "x", "s_x" => "z"}
    [cookies, Jar.new(cookies), Convertible.new(cookies), cookies.keys, cookies.keys.to_set, cookies.each_key].each do |existing|
      assert_equal ["s_1", "s", "s_0"], names("s", existing)
      result = split("s", "abc", existing, LARGE)
      assert_equal [["s", "abc"]], result.cookies
      assert_equal ["s_1", "s_0"], result.stale_names
    end
  end

  def test_join_reads_an_object_that_answers_the_index_operation
    cookies = split("s", "abcdefghijklmnopqrstuvwxyz", [], LARGE, 27).cookies.to_h
    assert_equal 3, cookies.length

    [cookies, Jar.new(cookies), IndexOnly.new(cookies)].each do |container|
      assert_equal "abcdefghijklmnopqrstuvwxyz", join("s", container)
    end
    assert_nil join("s", Jar.new({}))
    assert_nil join("s", cookies.transform_keys(&:to_sym))
  end

  # --- Names ----------------------------------------------------------------

  def test_a_name_that_is_not_a_string_raises_argument_error
    [nil, :s, 7, ["s"], Object.new].each do |name|
      assert_raises(ArgumentError) { join(name, {}) }
      assert_raises(ArgumentError) { names(name, []) }
      assert_raises(ArgumentError) { split(name, "abc", [], LARGE) }
    end
  end

  def test_a_name_has_no_largest_length
    name = "n" * 300
    long_element = "#{name}_#{"7" * 300}"

    assert_equal [name, "#{name}_0", long_element], names(name, [name, "#{name}_0", "#{name}x", long_element])
    assert_equal "abc", join(name, {name => "abc"})
    assert_equal "ab", join(name, {name => marker(2, "ab"), "#{name}_0" => "a", "#{name}_1" => "b"})

    value = "v" * 8_000
    result = split(name, value, [long_element], LARGE)
    assert_equal ["#{name}_0", "#{name}_1", "#{name}_2", name], result.cookies.map(&:first)
    assert_equal [long_element], result.stale_names
    assert_equal value, join(name, result.cookies.to_h)
  end

  # --- Sizes ----------------------------------------------------------------

  def test_a_size_that_is_not_an_integer_raises_argument_error
    [4.0, 3936.0, 1e6, Rational(4000, 1), nil, true, "4000", [4000]].each do |size|
      assert_raises(ArgumentError, size.inspect) { split("s", "abc", [], size) }
      assert_raises(ArgumentError, size.inspect) { split("s", "abc", [], size, 3936) }
      assert_raises(ArgumentError, size.inspect) { split("s", "abc", [], LARGE, size) }
    end
  end

  def test_a_size_can_be_larger_than_32_bits
    value = "abcdefghijklmnopqrstuvwxyz"

    [["abc", 27], [value, 27], [value, 2**40]].each do |text, max_cookie_size|
      expected = split("s", text, ["s_5"], LARGE, max_cookie_size)
      assert_equal expected, split("s", text, ["s_5"], 1_000_000_000_000, max_cookie_size)
      assert_equal expected, split("s", text, ["s_5"], 2**64, max_cookie_size)
    end
  end

  def test_the_default_of_max_cookie_size
    assert_equal 3936, SessionCookie::DEFAULT_MAX_COOKIE_SIZE

    name = "wos-session"
    fits = "v" * (3936 - name.length - 1)
    assert_equal [[name, fits]], split(name, fits, [], LARGE).cookies
    assert_equal split(name, "#{fits}v", [], LARGE, 3936), split(name, "#{fits}v", [], LARGE)
    assert_equal %w[wos-session_0 wos-session_1 wos-session], split(name, "#{fits}v", [], LARGE).cookies.map(&:first)
  end

  # --- The text of an error -------------------------------------------------
  #
  # A caller can give the arguments in the wrong sequence. The sealed session
  # is then the name. The tests assert that no text form of an error shows
  # the sealed session.

  def test_an_error_does_not_show_a_sealed_session_that_is_the_name
    sealed = sealed_session_with_a_slash
    cookies = {"wos-session" => "abc", sealed => "x", "#{sealed}_0" => "y"}

    refute_shows sealed, assert_raises(ArgumentError) { split(sealed, "wos-session", [], LARGE) }
    refute_shows sealed, assert_raises(ArgumentError) { split(sealed, "wos-session", cookies, LARGE, 100) }
    refute_shows sealed, assert_raises(ArgumentError) { join(sealed, cookies) }
    refute_shows sealed, assert_raises(ArgumentError) { names(sealed, cookies) }
  end

  def test_an_error_does_not_show_an_argument
    # A sealed session without "+", "/" and "=" is a valid name and a valid
    # value. This text is too long for one cookie.
    secret = sealed_session(4_000).delete("+/=")
    short = secret[0, 60]
    assert_operator secret.length, :>, 3936

    {
      "a name that is too long for one cookie" => -> { split(secret, "abc", [secret], LARGE) },
      "a name that is an Array" => -> { join([secret], {secret => secret}) },
      "a name that is a Symbol" => -> { names(short.to_sym, [short]) },
      "a value with a space" => -> { split("s", "#{secret} ", [], LARGE) },
      "a value that is an Array" => -> { split("s", [secret], [], LARGE) },
      "a total size that is too large" => -> { split("s", secret, [], 100) },
      "a max_cookie_size that is too small for one byte" => -> { split("s", secret, [], LARGE, 3) },
      "a max_cookie_size that is too small for the head cookie" => -> { split("s", short, [], LARGE, 10) },
      "a value that needs more than 999 chunks" => -> { split("s", secret, [], LARGE, 8) },
      "a max_total_size that is a String" => -> { split("s", "abc", [], secret) },
      "a max_cookie_size that is a String" => -> { split("s", "abc", [], LARGE, secret) },
      "existing_names that is a String" => -> { split("s", "abc", secret, LARGE) },
      "existing_names that is a Symbol" => -> { names("s", short.to_sym) },
      "existing_names with a pair" => -> { names("s", [[short, secret]]) },
      "existing_names whose to_hash gives a String" => -> { names("s", Convertible.new(secret)) },
      "cookies that is a String" => -> { join("s", secret) },
      "cookies that is a Symbol" => -> { join("s", short.to_sym) },
      "cookies that is an Array of pairs" => -> { join("s", [["s", secret]]) }
    }.each do |label, call|
      error = assert_raises(ArgumentError, label) { call.call }
      refute_shows secret, error
    end

    # A value that is a marker.
    marker_value = marker(3, secret)
    refute_shows marker_value, assert_raises(ArgumentError) { split("s", marker_value, [], LARGE) }
  end

  # A Struct and a MatchData raise an error for a key that they do not have.
  # The message of that error shows the key, and the key has the text of the
  # name.
  def test_an_error_of_the_cookies_object_does_not_show_the_name
    secret = sealed_session.delete("+/=")[0, 40]
    fetch_only = IndexOnly.new(Hash.new { |_hash, key| raise KeyError, "key not found: #{key.inspect}" })

    [Struct.new(:s).new("abc"), /(?<s>a)/.match("a"), fetch_only].each do |cookies|
      error = assert_raises(ArgumentError, cookies.class.to_s) { join(secret, cookies) }
      refute_shows secret, error
      assert_nil error.cause
    end

    # The head cookie has a marker, and the Struct has no member for the chunk
    # cookie.
    with_marker = Struct.new(secret.to_sym).new(marker(1, "abc"))
    refute_shows secret, assert_raises(ArgumentError) { join(secret, with_marker) }

    # The message of a NoMethodError shows the method name. For an object that
    # uses the key as a method name, the message shows the key. Thus the
    # function gives an ArgumentError with a fixed text for a NoMethodError of
    # the cookies object.
    [MethodLookup.new, IndexOnly.new(nil)].each do |cookies|
      error = assert_raises(ArgumentError, cookies.class.to_s) { join(secret, cookies) }
      refute_shows secret, error
      assert_nil error.cause
    end
  end

  # --- The result -----------------------------------------------------------

  def test_the_result_of_split
    name = +"s"
    value = +"abcdefghijklmnopqrstuvwxyz"
    existing = ["s_9", "s"]

    result = split(name, value, existing, LARGE, 27)

    assert_instance_of SessionCookie::SplitResult, result
    assert_equal [["s_0", "abcdefghijklmnopqrstuvw"], ["s_1", "xyz"], ["s", "chunks-2-71c480df93d6ae2f"]], result.cookies
    assert_equal ["s_9"], result.stale_names
    assert_equal({cookies: result.cookies, stale_names: ["s_9"]}, result.to_h)
    assert_predicate result, :frozen?
    assert_predicate result.cookies, :frozen?
    assert_predicate result.stale_names, :frozen?
    # The function does not change the objects of the caller.
    refute_predicate name, :frozen?
    refute_predicate value, :frozen?
    refute_predicate existing, :frozen?
    assert_equal ["s_9", "s"], existing

    small = +"abc"
    assert_equal [["s", "abc"]], split(name, small, existing, LARGE).cookies
    refute_predicate name, :frozen?
    refute_predicate small, :frozen?
  end

  def test_split_gives_no_result_with_an_error
    result = nil
    assert_raises(ArgumentError) { result = split("s", "abcdefghijklmnopqrstuvwxyz", [], 10, 27) }
    assert_nil result
  end

  def test_the_public_names
    assert_equal %i[join_session_cookie session_cookie_names split_session_cookie], SessionCookie.singleton_methods.sort
    assert_equal %i[DEFAULT_MAX_COOKIE_SIZE SplitResult], SessionCookie.constants.sort
  end

  # --- The sealed session of the SDK ----------------------------------------

  def test_a_sealed_session_goes_through_split_and_join
    manager = WorkOS::Client.new(api_key: "sk_test_session_cookie", client_id: "client_001").session_manager
    random = Random.new(7)
    access_token = Array.new(9_000) { BASE64_CHARACTERS.sample(random: random) }.join
    sealed = manager.seal_session_from_auth_response(
      access_token: access_token,
      refresh_token: "refresh_token_001",
      cookie_password: PASSWORD
    )
    assert_operator sealed.bytesize, :>, 4096

    result = split("wos-session", sealed, [], 20_000)

    assert_operator result.cookies.length, :>, 2
    result.cookies.each do |cookie_name, cookie_value|
      assert_operator size_of(cookie_name, cookie_value), :<=, 3936
    end
    joined = join("wos-session", result.cookies.to_h)
    assert_equal sealed, joined
    assert_equal access_token, manager.unseal_data(joined, PASSWORD).fetch("access_token")
    # The size counts 3 bytes for each "+", "/" and "=" of the sealed value.
    assert_raises(ArgumentError) { split("wos-session", sealed, [], sealed.bytesize) }
  end

  def test_a_reader_that_does_not_use_join_cannot_read_a_session_in_chunks
    manager = WorkOS::Client.new(api_key: "sk_test_session_cookie", client_id: "client_001").session_manager
    sealed = manager.seal_data({"access_token" => "a" * 6_000, "refresh_token" => "r"}, PASSWORD)
    cookies = split("wos-session", sealed, [], 20_000).cookies.to_h

    result = manager.authenticate(seal_data: cookies.fetch("wos-session"), cookie_password: PASSWORD)

    assert_equal WorkOS::SessionManager::INVALID_SESSION_COOKIE, result.reason
    assert_equal sealed, join("wos-session", cookies)
  end

  # --- The deploy sequence --------------------------------------------------

  def test_a_writer_of_one_cookie_deletes_the_chunk_cookies
    jar = {"theme" => "dark"}.merge(split("s", "abcdefghijklmnopqrstuvwxyz", [], LARGE, 27).cookies.to_h)
    assert_equal %w[theme s_0 s_1 s], jar.keys

    # This writer does not use split. It writes the session in one cookie and
    # deletes each other session cookie name.
    stale = names("s", jar.keys) - ["s"]
    jar = jar.except(*stale).merge("s" => "NEW")

    assert_equal({"theme" => "dark", "s" => "NEW"}, jar)
    assert_equal "NEW", join("s", jar)
  end

  def test_a_writer_that_leaves_the_chunk_cookies_makes_the_cookie_header_larger
    value = "v" * 9_000
    chunks = split("s", value, [], LARGE).cookies.to_h
    one_cookie = "w" * 3_000

    left = chunks.merge("s" => one_cookie)

    assert_equal one_cookie, join("s", left)
    assert_operator total_size_of(left.to_a), :>, total_size_of(chunks.to_a) + 2_900
  end

  private

  def split(...)
    SessionCookie.split_session_cookie(...)
  end

  def join(name, cookies)
    SessionCookie.join_session_cookie(name, cookies)
  end

  def names(name, existing_names)
    SessionCookie.session_cookie_names(name, existing_names)
  end

  def tag(value)
    Digest::SHA256.hexdigest(value)[0, 16]
  end

  def marker(count, value)
    "chunks-#{count}-#{tag(value)}"
  end

  # Gives a sealed session of the SDK.
  def sealed_session(access_token_length = 600)
    manager = WorkOS::Client.new(api_key: "sk_test_session_cookie", client_id: "client_001").session_manager
    manager.seal_session_from_auth_response(
      access_token: "a" * access_token_length,
      refresh_token: "refresh_token_001",
      cookie_password: PASSWORD
    )
  end

  # Gives a sealed session of the SDK that has a "/". The "/" is not a name
  # character, so the sealed session is not a valid name.
  def sealed_session_with_a_slash
    loop do
      sealed = sealed_session
      return sealed if sealed.include?("/")
    end
  end

  # Asserts that no text form of the error has 8 characters of the secret text
  # in sequence. The same is necessary for each cause of the error.
  def refute_shows(secret, error)
    parts = (0..secret.length - 8).map { |start| secret[start, 8] }.uniq
    while error
      [error.message, error.inspect, error.detailed_message(highlight: false)].each do |text|
        assert_nil parts.find { |part| text.include?(part) }, "A text form of the error shows a part of the argument"
      end
      error = error.cause
    end
  end

  # The largest size of a text in a header. A framework can write each byte
  # that is not an ASCII letter, a digit, "-", "_" or "." in the
  # percent-encoded form.
  def wire(text)
    text.gsub(/[^A-Za-z0-9._-]/, "%00").bytesize
  end

  def size_of(cookie_name, cookie_value)
    wire(cookie_name) + 1 + wire(cookie_value)
  end

  # The size of the value of the `Cookie` header that has these cookies.
  def total_size_of(cookies)
    cookies.map { |cookie_name, cookie_value| "#{wire_text(cookie_name)}=#{wire_text(cookie_value)}" }.join("; ").bytesize
  end

  def wire_text(text)
    text.gsub(/[^A-Za-z0-9._-]/, "%00")
  end

  # An oracle for a session cookie name that does not use the SDK.
  def session_name?(name, candidate)
    return true if candidate == name

    candidate.start_with?("#{name}_") && candidate.delete_prefix("#{name}_").match?(/\A[0-9]+\z/)
  end

  def random_name(random)
    Array.new(random.rand(1..12)) { NAME_CHARACTERS.sample(random: random) }.join
  end

  def random_value(random, length)
    characters = [VALUE_CHARACTERS, BASE64_CHARACTERS, %w[+ / = a]].sample(random: random)
    Array.new(length) { characters.sample(random: random) }.join
  end

  # The request cookies before the write: cookies of an earlier session, and
  # cookies that are not a full session.
  def random_jar(random, name)
    jar = {"theme" => "dark", "#{name}x" => "1", "#{name}_x" => "2", "#{name}_" => "3", "#{name}_1_2" => "4"}
    case random.rand(5)
    when 0
      jar.merge!(split(name, random_value(random, random.rand(1..2000)), [], LARGE, wire(name) + random.rand(34..120)).cookies.to_h)
    when 1
      jar[name] = random_value(random, random.rand(1..50))
    when 2
      jar[name] = marker(random.rand(1..40), random_value(random, 20))
    end
    random.rand(4).times { jar["#{name}_#{random.rand(60)}"] = random_value(random, random.rand(1..30)) }
    jar["#{name}_00"] = "zero" if random.rand(3).zero?
    jar["#{name}_007"] = "seven" if random.rand(3).zero?
    jar.delete(jar.keys.sample(random: random)) if random.rand(3).zero?
    jar.to_a.shuffle(random: random).to_h
  end

  def text(spec)
    return spec unless spec.is_a?(Hash) && spec.key?("repeat")

    repeat = spec.fetch("repeat")
    offset = spec.fetch("offset", 0) % repeat.length
    bytes = spec.fetch("bytes")
    (repeat * ((offset + bytes) / repeat.length + 1))[offset, bytes]
  end

  def texts(cookies)
    cookies.transform_values { |value| text(value) }
  end

  def pairs(cookies)
    cookies.map { |cookie_name, value| [cookie_name, text(value)] }
  end

  def existing_names_of(input)
    existing = input.fetch("existing_names")
    (input["container"] == "ruby_set") ? Set.new(existing) : existing
  end

  def cookies_of(input)
    cookies = input.fetch("cookies")
    cookies = texts(cookies) if cookies.is_a?(Hash)
    case input["container"]
    when "index_object" then IndexOnly.new(cookies)
    when "ruby_object" then Object.new
    else cookies
    end
  end

  def run_split(test_case)
    input = test_case.fetch("in")
    arguments = [input.fetch("name"), text(input.fetch("value")), existing_names_of(input), input.fetch("max_total_size")]
    arguments << input.fetch("max_cookie_size") if input.key?("max_cookie_size")
    return assert_raises(ArgumentError) { split(*arguments) } if test_case.key?("error")

    result = split(*arguments)
    assert_equal pairs(test_case.fetch("expect").fetch("cookies")), result.cookies
    assert_equal test_case.fetch("expect").fetch("stale_names"), result.stale_names
  end

  def run_join(test_case)
    input = test_case.fetch("in")
    return assert_raises(ArgumentError) { join(input.fetch("name"), cookies_of(input)) } if test_case.key?("error")

    result = join(input.fetch("name"), cookies_of(input))
    expected = text(test_case.fetch("expect"))
    expected.nil? ? assert_nil(result) : assert_equal(expected, result)
  end

  def run_names(test_case)
    input = test_case.fetch("in")
    return assert_raises(ArgumentError) { names(input.fetch("name"), existing_names_of(input)) } if test_case.key?("error")

    assert_equal test_case.fetch("expect"), names(input.fetch("name"), existing_names_of(input))
  end

  def run_scenario(test_case)
    scenario = test_case.fetch("scenario")
    expect = test_case.fetch("expect")
    name = scenario.fetch("name")
    value = text(scenario.fetch("value"))
    start = pairs(scenario.fetch("jar")).to_h

    # 1. The session before the write.
    expect.fetch("join_before").nil? ? assert_nil(join(name, start)) : assert_equal(text(expect.fetch("join_before")), join(name, start))

    # 2. The names of the request cookies are existing_names.
    arguments = [name, value, start.keys, scenario.fetch("max_total_size")]
    arguments << scenario.fetch("max_cookie_size") if scenario.key?("max_cookie_size")
    result = split(*arguments)
    assert_equal pairs(expect.fetch("cookies")), result.cookies
    assert_equal expect.fetch("stale_names"), result.stale_names

    # 3. The application writes the cookies and does not delete stale_names.
    without_delete = start.merge(result.cookies.to_h)
    assert_equal texts(expect.fetch("jar_without_delete")), without_delete
    assert_equal text(expect.fetch("join")), join(name, without_delete)

    # 4. The application deletes stale_names and writes the cookies.
    with_delete = start.except(*result.stale_names).merge(result.cookies.to_h)
    assert_equal texts(expect.fetch("jar_with_delete")), with_delete
    assert_equal text(expect.fetch("join")), join(name, with_delete)

    # 5. The session cookie names are the names of the written cookies.
    assert_equal result.cookies.map(&:first).sort, names(name, with_delete.keys).sort

    # 6. A logout deletes each session cookie name.
    [without_delete, with_delete].each do |jar|
      after_logout = jar.except(*names(name, jar.keys))
      assert_equal texts(expect.fetch("jar_after_logout")), after_logout
      assert_nil join(name, after_logout)
    end
  end
end
