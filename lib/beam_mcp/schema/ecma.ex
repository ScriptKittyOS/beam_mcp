# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.Schema.ECMA do
  @moduledoc false
  # A `pattern` read as ECMA-262 reads it (`new RegExp(pattern, "u")`, which is how a
  # client's validator compiles one), and written out for the runtime's library.
  #
  # The pattern is parsed by ECMA-262's grammar with the `u` flag, and nothing else is read:
  # a pattern that grammar refuses is refused here, by what it holds (an atomic group, a
  # possessive quantifier, `\Q`, a verb), and a pattern it accepts is written out so that the
  # library matches what an ECMA-262 engine matches. Every class is written as the code points
  # it holds (`\s`, `\S`, `.`, `\d`, `\w` and every `[...]`), because the library's own `\s`
  # and `.` are not ECMA-262's (`\s` lacks the no-break space and eleven more, `.` matches a
  # carriage return, U+2028 and U+2029). What is written out holds no construct the runtime
  # cannot bound: no verb, no recursion, no `\X`, no script run.
  #
  # WHAT IS REFUSED THOUGH ECMA-262 ACCEPTS IT, each for a measured reason:
  #   * a back-reference whose meaning differs: ECMA-262 clears a group's capture at each
  #     repetition of a quantified atom around it, and reads a lookbehind right to left; the
  #     library does neither. So a back-reference to a group inside a repeated atom, inside a
  #     lookbehind, or around the reference itself, and any back-reference inside a lookbehind;
  #   * a count above 65,535 (`a{70000}`): the library holds no larger one;
  #   * `\p{Bidi_Mirrored}`, and `\p{scx=Common}` and `\p{scx=Inherited}` with their aliases:
  #     the library's sets for them differ from ECMA-262's (measured on PCRE2 10.47 and 10.48);
  #     `\p{Changes_When_NFKC_Casefolded}`: the library has no such property.
  # A pattern the library cannot compile once written out (a lookbehind it cannot bound, a
  # script newer than its Unicode tables) is refused by the caller with the library's reason.
  #
  # A back-reference to a group that has not matched matches the empty string in ECMA-262 and
  # fails in the library: each is written `(?(n)\g{n}|)`, which is ECMA-262's reading.
  # A lone surrogate (`\uD800`) is written as nothing that matches: a string a check reads is
  # UTF-8, and `BeamMCP.JSON` refuses a lone surrogate's escape.

  @max_count 65_535
  @max_code_point 0x10FFFF
  @surrogates {0xD800, 0xDFFF}

  @digit [{?0, ?9}]
  @word [{?0, ?9}, {?A, ?Z}, {?_, ?_}, {?a, ?z}]
  # ECMA-262's WhiteSpace and LineTerminator: TAB, LF, VT, FF, CR, SP, U+FEFF, U+2028,
  # U+2029 and every Zs (Unicode 17). Checked against node 22's `/\s/u` over every code point.
  @space [
    {0x09, 0x0D},
    {0x20, 0x20},
    {0xA0, 0xA0},
    {0x1680, 0x1680},
    {0x2000, 0x200A},
    {0x2028, 0x2029},
    {0x202F, 0x202F},
    {0x205F, 0x205F},
    {0x3000, 0x3000},
    {0xFEFF, 0xFEFF}
  ]
  # `.`: every code point but the four LineTerminators.
  @line_terminators [{0x0A, 0x0A}, {0x0D, 0x0D}, {0x2028, 0x2029}]

  # The property names ECMA-262 reads (its tables of non-binary and binary properties), with
  # the values of Unicode 17.0's PropertyValueAliases.txt. Katakana_Or_Hiragana (Hrkt) is
  # left out: ECMA-262 does not read it (node 22 refuses it).
  @general_categories [
    {"C", "Other"},
    {"Cc", "Control", "cntrl"},
    {"Cf", "Format"},
    {"Cn", "Unassigned"},
    {"Co", "Private_Use"},
    {"Cs", "Surrogate"},
    {"L", "Letter"},
    {"LC", "Cased_Letter"},
    {"Ll", "Lowercase_Letter"},
    {"Lm", "Modifier_Letter"},
    {"Lo", "Other_Letter"},
    {"Lt", "Titlecase_Letter"},
    {"Lu", "Uppercase_Letter"},
    {"M", "Mark", "Combining_Mark"},
    {"Mc", "Spacing_Mark"},
    {"Me", "Enclosing_Mark"},
    {"Mn", "Nonspacing_Mark"},
    {"N", "Number"},
    {"Nd", "Decimal_Number", "digit"},
    {"Nl", "Letter_Number"},
    {"No", "Other_Number"},
    {"P", "Punctuation", "punct"},
    {"Pc", "Connector_Punctuation"},
    {"Pd", "Dash_Punctuation"},
    {"Pe", "Close_Punctuation"},
    {"Pf", "Final_Punctuation"},
    {"Pi", "Initial_Punctuation"},
    {"Po", "Other_Punctuation"},
    {"Ps", "Open_Punctuation"},
    {"S", "Symbol"},
    {"Sc", "Currency_Symbol"},
    {"Sk", "Modifier_Symbol"},
    {"Sm", "Math_Symbol"},
    {"So", "Other_Symbol"},
    {"Z", "Separator"},
    {"Zl", "Line_Separator"},
    {"Zp", "Paragraph_Separator"},
    {"Zs", "Space_Separator"}
  ]

  @scripts [
    {"Adlm", "Adlam"},
    {"Aghb", "Caucasian_Albanian"},
    {"Ahom", "Ahom"},
    {"Arab", "Arabic"},
    {"Armi", "Imperial_Aramaic"},
    {"Armn", "Armenian"},
    {"Avst", "Avestan"},
    {"Bali", "Balinese"},
    {"Bamu", "Bamum"},
    {"Bass", "Bassa_Vah"},
    {"Batk", "Batak"},
    {"Beng", "Bengali"},
    {"Berf", "Beria_Erfe"},
    {"Bhks", "Bhaiksuki"},
    {"Bopo", "Bopomofo"},
    {"Brah", "Brahmi"},
    {"Brai", "Braille"},
    {"Bugi", "Buginese"},
    {"Buhd", "Buhid"},
    {"Cakm", "Chakma"},
    {"Cans", "Canadian_Aboriginal"},
    {"Cari", "Carian"},
    {"Cham", "Cham"},
    {"Cher", "Cherokee"},
    {"Chrs", "Chorasmian"},
    {"Copt", "Coptic", "Qaac"},
    {"Cpmn", "Cypro_Minoan"},
    {"Cprt", "Cypriot"},
    {"Cyrl", "Cyrillic"},
    {"Deva", "Devanagari"},
    {"Diak", "Dives_Akuru"},
    {"Dogr", "Dogra"},
    {"Dsrt", "Deseret"},
    {"Dupl", "Duployan"},
    {"Egyp", "Egyptian_Hieroglyphs"},
    {"Elba", "Elbasan"},
    {"Elym", "Elymaic"},
    {"Ethi", "Ethiopic"},
    {"Gara", "Garay"},
    {"Geor", "Georgian"},
    {"Glag", "Glagolitic"},
    {"Gong", "Gunjala_Gondi"},
    {"Gonm", "Masaram_Gondi"},
    {"Goth", "Gothic"},
    {"Gran", "Grantha"},
    {"Grek", "Greek"},
    {"Gujr", "Gujarati"},
    {"Gukh", "Gurung_Khema"},
    {"Guru", "Gurmukhi"},
    {"Hang", "Hangul"},
    {"Hani", "Han"},
    {"Hano", "Hanunoo"},
    {"Hatr", "Hatran"},
    {"Hebr", "Hebrew"},
    {"Hira", "Hiragana"},
    {"Hluw", "Anatolian_Hieroglyphs"},
    {"Hmng", "Pahawh_Hmong"},
    {"Hmnp", "Nyiakeng_Puachue_Hmong"},
    {"Hung", "Old_Hungarian"},
    {"Ital", "Old_Italic"},
    {"Java", "Javanese"},
    {"Kali", "Kayah_Li"},
    {"Kana", "Katakana"},
    {"Kawi", "Kawi"},
    {"Khar", "Kharoshthi"},
    {"Khmr", "Khmer"},
    {"Khoj", "Khojki"},
    {"Kits", "Khitan_Small_Script"},
    {"Knda", "Kannada"},
    {"Krai", "Kirat_Rai"},
    {"Kthi", "Kaithi"},
    {"Lana", "Tai_Tham"},
    {"Laoo", "Lao"},
    {"Latn", "Latin"},
    {"Lepc", "Lepcha"},
    {"Limb", "Limbu"},
    {"Lina", "Linear_A"},
    {"Linb", "Linear_B"},
    {"Lisu", "Lisu"},
    {"Lyci", "Lycian"},
    {"Lydi", "Lydian"},
    {"Mahj", "Mahajani"},
    {"Maka", "Makasar"},
    {"Mand", "Mandaic"},
    {"Mani", "Manichaean"},
    {"Marc", "Marchen"},
    {"Medf", "Medefaidrin"},
    {"Mend", "Mende_Kikakui"},
    {"Merc", "Meroitic_Cursive"},
    {"Mero", "Meroitic_Hieroglyphs"},
    {"Mlym", "Malayalam"},
    {"Modi", "Modi"},
    {"Mong", "Mongolian"},
    {"Mroo", "Mro"},
    {"Mtei", "Meetei_Mayek"},
    {"Mult", "Multani"},
    {"Mymr", "Myanmar"},
    {"Nagm", "Nag_Mundari"},
    {"Nand", "Nandinagari"},
    {"Narb", "Old_North_Arabian"},
    {"Nbat", "Nabataean"},
    {"Newa", "Newa"},
    {"Nkoo", "Nko"},
    {"Nshu", "Nushu"},
    {"Ogam", "Ogham"},
    {"Olck", "Ol_Chiki"},
    {"Onao", "Ol_Onal"},
    {"Orkh", "Old_Turkic"},
    {"Orya", "Oriya"},
    {"Osge", "Osage"},
    {"Osma", "Osmanya"},
    {"Ougr", "Old_Uyghur"},
    {"Palm", "Palmyrene"},
    {"Pauc", "Pau_Cin_Hau"},
    {"Perm", "Old_Permic"},
    {"Phag", "Phags_Pa"},
    {"Phli", "Inscriptional_Pahlavi"},
    {"Phlp", "Psalter_Pahlavi"},
    {"Phnx", "Phoenician"},
    {"Plrd", "Miao"},
    {"Prti", "Inscriptional_Parthian"},
    {"Rjng", "Rejang"},
    {"Rohg", "Hanifi_Rohingya"},
    {"Runr", "Runic"},
    {"Samr", "Samaritan"},
    {"Sarb", "Old_South_Arabian"},
    {"Saur", "Saurashtra"},
    {"Sgnw", "SignWriting"},
    {"Shaw", "Shavian"},
    {"Shrd", "Sharada"},
    {"Sidd", "Siddham"},
    {"Sidt", "Sidetic"},
    {"Sind", "Khudawadi"},
    {"Sinh", "Sinhala"},
    {"Sogd", "Sogdian"},
    {"Sogo", "Old_Sogdian"},
    {"Sora", "Sora_Sompeng"},
    {"Soyo", "Soyombo"},
    {"Sund", "Sundanese"},
    {"Sunu", "Sunuwar"},
    {"Sylo", "Syloti_Nagri"},
    {"Syrc", "Syriac"},
    {"Tagb", "Tagbanwa"},
    {"Takr", "Takri"},
    {"Tale", "Tai_Le"},
    {"Talu", "New_Tai_Lue"},
    {"Taml", "Tamil"},
    {"Tang", "Tangut"},
    {"Tavt", "Tai_Viet"},
    {"Tayo", "Tai_Yo"},
    {"Telu", "Telugu"},
    {"Tfng", "Tifinagh"},
    {"Tglg", "Tagalog"},
    {"Thaa", "Thaana"},
    {"Thai", "Thai"},
    {"Tibt", "Tibetan"},
    {"Tirh", "Tirhuta"},
    {"Tnsa", "Tangsa"},
    {"Todr", "Todhri"},
    {"Tols", "Tolong_Siki"},
    {"Toto", "Toto"},
    {"Tutg", "Tulu_Tigalari"},
    {"Ugar", "Ugaritic"},
    {"Vaii", "Vai"},
    {"Vith", "Vithkuqi"},
    {"Wara", "Warang_Citi"},
    {"Wcho", "Wancho"},
    {"Xpeo", "Old_Persian"},
    {"Xsux", "Cuneiform"},
    {"Yezi", "Yezidi"},
    {"Yiii", "Yi"},
    {"Zanb", "Zanabazar_Square"},
    {"Zinh", "Inherited", "Qaai"},
    {"Zyyy", "Common"},
    {"Zzzz", "Unknown"}
  ]

  @binary_properties [
    {"ASCII"},
    {"AHex", "ASCII_Hex_Digit"},
    {"Alpha", "Alphabetic"},
    {"Any"},
    {"Assigned"},
    {"Bidi_C", "Bidi_Control"},
    {"Bidi_M", "Bidi_Mirrored"},
    {"CI", "Case_Ignorable"},
    {"Cased"},
    {"CWCF", "Changes_When_Casefolded"},
    {"CWCM", "Changes_When_Casemapped"},
    {"CWL", "Changes_When_Lowercased"},
    {"CWKCF", "Changes_When_NFKC_Casefolded"},
    {"CWT", "Changes_When_Titlecased"},
    {"CWU", "Changes_When_Uppercased"},
    {"Dash"},
    {"DI", "Default_Ignorable_Code_Point"},
    {"Dep", "Deprecated"},
    {"Dia", "Diacritic"},
    {"Emoji"},
    {"EComp", "Emoji_Component"},
    {"EMod", "Emoji_Modifier"},
    {"EBase", "Emoji_Modifier_Base"},
    {"EPres", "Emoji_Presentation"},
    {"ExtPict", "Extended_Pictographic"},
    {"Ext", "Extender"},
    {"Gr_Base", "Grapheme_Base"},
    {"Gr_Ext", "Grapheme_Extend"},
    {"Hex", "Hex_Digit"},
    {"IDSB", "IDS_Binary_Operator"},
    {"IDST", "IDS_Trinary_Operator"},
    {"IDC", "ID_Continue"},
    {"IDS", "ID_Start"},
    {"Ideo", "Ideographic"},
    {"Join_C", "Join_Control"},
    {"LOE", "Logical_Order_Exception"},
    {"Lower", "Lowercase"},
    {"Math"},
    {"NChar", "Noncharacter_Code_Point"},
    {"Pat_Syn", "Pattern_Syntax"},
    {"Pat_WS", "Pattern_White_Space"},
    {"QMark", "Quotation_Mark"},
    {"Radical"},
    {"RI", "Regional_Indicator"},
    {"STerm", "Sentence_Terminal"},
    {"SD", "Soft_Dotted"},
    {"Term", "Terminal_Punctuation"},
    {"UIdeo", "Unified_Ideograph"},
    {"Upper", "Uppercase"},
    {"VS", "Variation_Selector"},
    {"WSpace", "White_Space", "space"},
    {"XIDC", "XID_Continue"},
    {"XIDS", "XID_Start"}
  ]

  # What the library calls each one. A General_Category by its short name, a Script and a
  # Script_Extensions by `sc:` and `scx:` with the short name, a binary property by its long
  # name. `Assigned` is not the library's: it is every code point not unassigned.
  @property_names (for names <- @general_categories, name <- Tuple.to_list(names), into: %{} do
                     {{:gc, name}, {true, elem(names, 0)}}
                   end)
                  |> Map.merge(
                    for names <- @scripts,
                        name <- Tuple.to_list(names),
                        kind <- [:sc, :scx],
                        into: %{} do
                      {{kind, name}, {true, "#{kind}:#{elem(names, 0)}"}}
                    end
                  )
                  |> Map.merge(
                    for names <- @binary_properties, name <- Tuple.to_list(names), into: %{} do
                      long = names |> Tuple.to_list() |> Enum.max_by(&String.length/1)
                      {{:binary, name}, {true, long}}
                    end
                  )
                  |> Map.put({:binary, "Assigned"}, {false, "Cn"})

  @property_refused (for name <- ["Bidi_M", "Bidi_Mirrored"] do
                       {{:binary, name},
                        "its set is not ECMA-262's in this runtime's library (measured)"}
                     end) ++
                      (for name <- ["CWKCF", "Changes_When_NFKC_Casefolded"] do
                         {{:binary, name}, "this runtime's library does not have it"}
                       end) ++
                      (for name <- ["Zinh", "Inherited", "Qaai", "Zyyy", "Common"] do
                         {{:scx, name},
                          "its set is not ECMA-262's in this runtime's library (measured)"}
                       end)
  @property_refused Map.new(@property_refused)

  @syntax_characters ~c"^$\\.*+?()[]{}|"

  @doc false
  # The pattern written out for the library, or why ECMA-262 does not read it so.
  @spec translate(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def translate(pattern) when is_binary(pattern) do
    if String.valid?(pattern) do
      chars = String.to_charlist(pattern)
      {tree, _} = parse_pattern(chars)
      check_references(tree)
      {:ok, IO.iodata_to_binary(emit(tree))}
    else
      {:error, "it is not UTF-8 text"}
    end
  catch
    {:ecma, at, what} -> {:error, "#{what} (at character #{at})"}
  end

  # ---------------------------------------------------------------------------------------
  # Parsing. State: the characters left, the position of the first of them (from 1), and the
  # groups so far. A capturing group's number is its place among the opening parentheses, as
  # in both dialects.

  defp parse_pattern(chars) do
    st = %{rest: chars, at: 1, groups: 0, names: %{}, refs: []}
    {tree, st} = disjunction(st)

    case st.rest do
      [] -> :ok
      [?) | _] -> fail(st, "a `)` with no group to close")
    end

    # Names and numbers both resolved against the whole pattern: ECMA-262 lets a reference
    # come before its group.
    Enum.each(st.refs, fn
      {:number, n, at} when n > st.groups ->
        throw({:ecma, at, "a back-reference to group #{n}, and the pattern has #{st.groups}"})

      {:name, name, at} when not is_map_key(st.names, name) ->
        throw({:ecma, at, "a back-reference to a group named #{name}, which there is not"})

      _ ->
        :ok
    end)

    {resolve(tree, st.names), st}
  end

  defp resolve({:ref, {:name, name}, at}, names), do: {:ref, Map.fetch!(names, name), at}
  defp resolve({:ref, {:number, n}, at}, _names), do: {:ref, n, at}

  defp resolve({:alt, seqs}, names),
    do: {:alt, Enum.map(seqs, &Enum.map(&1, fn t -> resolve(t, names) end))}

  defp resolve({:paren, kind, inner}, names), do: {:paren, kind, resolve(inner, names)}

  defp resolve({:quant, atom, min, max, lazy}, names),
    do: {:quant, resolve(atom, names), min, max, lazy}

  defp resolve(other, _names), do: other

  defp disjunction(st) do
    {seq, st} = alternative(st, [])

    case st.rest do
      [?| | rest] ->
        {{:alt, seqs}, st} = disjunction(advance(st, rest, 1))
        {{:alt, [seq | seqs]}, st}

      _ ->
        {{:alt, [seq]}, st}
    end
  end

  defp alternative(%{rest: []} = st, acc), do: {Enum.reverse(acc), st}
  defp alternative(%{rest: [c | _]} = st, acc) when c in [?|, ?)], do: {Enum.reverse(acc), st}

  defp alternative(st, acc) do
    {term, st} = term(st)
    alternative(st, [term | acc])
  end

  defp term(%{rest: [?^ | rest]} = st), do: assertion(:start, advance(st, rest, 1))
  defp term(%{rest: [?$ | rest]} = st), do: assertion(:end, advance(st, rest, 1))
  defp term(%{rest: [?\\, ?b | rest]} = st), do: assertion(:word, advance(st, rest, 2))
  defp term(%{rest: [?\\, ?B | rest]} = st), do: assertion(:not_word, advance(st, rest, 2))
  defp term(%{rest: [?(, ??, ?= | rest]} = st), do: look(:ahead, true, advance(st, rest, 3))
  defp term(%{rest: [?(, ??, ?! | rest]} = st), do: look(:ahead, false, advance(st, rest, 3))
  defp term(%{rest: [?(, ??, ?<, ?= | rest]} = st), do: look(:behind, true, advance(st, rest, 4))
  defp term(%{rest: [?(, ??, ?<, ?! | rest]} = st), do: look(:behind, false, advance(st, rest, 4))

  defp term(st) do
    {atom, st} = atom(st)
    quantifier(atom, st)
  end

  # An assertion takes no quantifier under `u`.
  defp assertion(kind, st) do
    no_quantifier(st, "an assertion")
    {{:assert, kind}, st}
  end

  defp look(direction, positive?, st) do
    {inner, st} = disjunction(st)
    st = close_group(st)
    no_quantifier(st, "a lookahead or lookbehind")
    {{:paren, {:look, direction, positive?}, inner}, st}
  end

  defp no_quantifier(%{rest: [c | _]} = st, what) when c in [?*, ?+, ??, ?{],
    do: fail(st, "a quantifier after #{what}, which ECMA-262 does not repeat")

  defp no_quantifier(_st, _what), do: :ok

  defp close_group(%{rest: [?) | rest]} = st), do: advance(st, rest, 1)
  defp close_group(st), do: fail(st, "a group that is not closed")

  # Atoms.
  defp atom(%{rest: [?. | rest]} = st),
    do: {{:set, :none_of, @line_terminators, []}, advance(st, rest, 1)}

  defp atom(%{rest: [?(, ??, ?: | rest]} = st) do
    {inner, st} = disjunction(advance(st, rest, 3))
    {{:paren, :plain, inner}, close_group(st)}
  end

  defp atom(%{rest: [?(, ??, ?< | rest]} = st) do
    st = advance(st, rest, 3)
    {name, st} = group_name(st)
    if is_map_key(st.names, name), do: fail(st, "a second group named #{name}")
    n = st.groups + 1
    st = %{st | groups: n, names: Map.put(st.names, name, n)}
    {inner, st} = disjunction(st)
    {{:paren, {:capture, n}, inner}, close_group(st)}
  end

  defp atom(%{rest: [?(, ?? | _]} = st), do: fail(st, pcre_group(st.rest))

  defp atom(%{rest: [?(, ?* | _]} = st),
    do: fail(st, "a verb or option `(*...)`, which ECMA-262 does not have")

  defp atom(%{rest: [?( | rest]} = st) do
    n = st.groups + 1
    {inner, st} = disjunction(%{advance(st, rest, 1) | groups: n})
    {{:paren, {:capture, n}, inner}, close_group(st)}
  end

  defp atom(%{rest: [?[ | rest]} = st), do: class(advance(st, rest, 1))
  defp atom(%{rest: [?\\ | rest]} = st), do: atom_escape(advance(st, rest, 1))

  defp atom(%{rest: [c | _]} = st) when c in [?*, ?+, ??],
    do: fail(st, "a quantifier with nothing to repeat")

  defp atom(%{rest: [?{ | _]} = st), do: fail(st, "a `{` that begins no count")
  defp atom(%{rest: [?} | _]} = st), do: fail(st, "a `}` that closes no count")
  defp atom(%{rest: [?] | _]} = st), do: fail(st, "a `]` that closes no class")
  defp atom(%{rest: [c | rest]} = st), do: {{:char, c}, advance(st, rest, 1)}

  @pcre_groups %{
    ?> => "an atomic group `(?>`",
    ?| => "a branch reset `(?|`",
    ?# => "a comment `(?#`",
    ?( => "a conditional group `(?(`",
    ?C => "a callout `(?C`",
    ?P => "a group in Python's spelling `(?P`"
  }

  defp pcre_group([?(, ??, c | _]) when is_map_key(@pcre_groups, c),
    do: @pcre_groups[c] <> ", which ECMA-262 does not have"

  defp pcre_group([?(, ??, c | _]) when c in [?R, ?&, ?+] or c in ?0..?9,
    do: "a recursion or subroutine call, which ECMA-262 does not have"

  defp pcre_group([?(, ??, c | _]) when c == ?- or c in ?a..?z or c in ?A..?Z,
    do: "inline options `(?#{[c]}`, which this reader does not take"

  defp pcre_group([?(, ??, _ | _]), do: "a group ECMA-262 does not have"

  defp pcre_group(_rest), do: "a group that is not closed"

  # Quantifiers.
  defp quantifier(atom, %{rest: [?* | rest]} = st),
    do: lazy(atom, 0, :infinity, advance(st, rest, 1))

  defp quantifier(atom, %{rest: [?+ | rest]} = st),
    do: lazy(atom, 1, :infinity, advance(st, rest, 1))

  defp quantifier(atom, %{rest: [?? | rest]} = st), do: lazy(atom, 0, 1, advance(st, rest, 1))

  defp quantifier(atom, %{rest: [?{ | rest]} = st) do
    st = advance(st, rest, 1)

    with {min, st} when is_integer(min) <- digits(st),
         {max, st} <- count_end(min, st) do
      if max != :infinity and max < min, do: fail(st, "a count whose numbers are out of order")

      if min > @max_count or (max != :infinity and max > @max_count),
        do: fail(st, "a count above 65,535, which this runtime's library cannot hold")

      lazy(atom, min, max, st)
    else
      _ -> fail(st, "a `{` that begins no count")
    end
  end

  defp quantifier(atom, st), do: {atom, st}

  defp count_end(min, %{rest: [?} | rest]} = st), do: {min, advance(st, rest, 1)}
  defp count_end(_min, %{rest: [?,, ?} | rest]} = st), do: {:infinity, advance(st, rest, 2)}

  defp count_end(_min, %{rest: [?, | rest]} = st) do
    case digits(advance(st, rest, 1)) do
      {max, %{rest: [?} | rest]} = st} when is_integer(max) -> {max, advance(st, rest, 1)}
      _ -> fail(st, "a `{` that begins no count")
    end
  end

  defp count_end(_min, st), do: fail(st, "a `{` that begins no count")

  defp digits(st), do: digits(st, nil)

  defp digits(%{rest: [d | rest]} = st, n) when d in ?0..?9,
    do: digits(advance(st, rest, 1), (n || 0) * 10 + d - ?0)

  defp digits(st, n), do: {n, st}

  defp lazy(atom, min, max, %{rest: [?? | rest]} = st),
    do: possessive(atom, min, max, true, advance(st, rest, 1))

  defp lazy(atom, min, max, st), do: possessive(atom, min, max, false, st)

  defp possessive(_atom, _min, _max, false, %{rest: [?+ | _]} = st),
    do: fail(st, "a possessive quantifier, which ECMA-262 does not have")

  defp possessive(_atom, _min, _max, _lazy, %{rest: [c | _]} = st) when c in [?*, ?+, ??, ?{],
    do: fail(st, "a quantifier with nothing to repeat")

  defp possessive(atom, min, max, lazy, st), do: {{:quant, atom, min, max, lazy}, st}

  # Escapes outside a class.
  defp atom_escape(%{rest: [d | _]} = st) when d in ?1..?9 do
    at = st.at - 1
    {n, st} = digits(st)
    {{:ref, {:number, n}, at}, %{st | refs: [{:number, n, at} | st.refs]}}
  end

  defp atom_escape(%{rest: [?k, ?< | rest]} = st) do
    at = st.at - 1
    {name, st} = group_name(advance(st, rest, 2))
    {{:ref, {:name, name}, at}, %{st | refs: [{:name, name, at} | st.refs]}}
  end

  defp atom_escape(%{rest: [?k | _]} = st), do: fail(st, "a `\\k` that names no group")

  defp atom_escape(st) do
    case class_escape(st, :outside) do
      {{:cp, c}, st} -> {{:char, c}, st}
      {set, st} -> {set, st}
    end
  end

  # An escape that is a set or a code point; `where` is :outside or :inside a class.
  defp class_escape(%{rest: [c | rest]} = st, _where) when c in ~c"dDwWsS" do
    {ranges, kind} =
      case c do
        ?d -> {@digit, :any_of}
        ?D -> {@digit, :none_of}
        ?w -> {@word, :any_of}
        ?W -> {@word, :none_of}
        ?s -> {@space, :any_of}
        ?S -> {@space, :none_of}
      end

    {{:set, kind, ranges, []}, advance(st, rest, 1)}
  end

  defp class_escape(%{rest: [p, ?{ | rest]} = st, _where) when p in [?p, ?P] do
    {property, st} = property(advance(st, rest, 2), st.at - 1)
    {positive, name} = property
    positive = if p == ?p, do: positive, else: not positive
    {{:set, :any_of, [], [{positive, name}]}, st}
  end

  defp class_escape(%{rest: [p | _]} = st, _where) when p in [?p, ?P],
    do: fail(st, "a property `\\#{[p]}` without braces, which ECMA-262 does not read")

  defp class_escape(%{rest: [c | rest]} = st, _where) when c in ~c"fnrtv" do
    cp = %{?f => 0x0C, ?n => 0x0A, ?r => 0x0D, ?t => 0x09, ?v => 0x0B}[c]
    {{:cp, cp}, advance(st, rest, 1)}
  end

  defp class_escape(%{rest: [?c, l | rest]} = st, _where) when l in ?a..?z or l in ?A..?Z,
    do: {{:cp, rem(l, 32)}, advance(st, rest, 2)}

  defp class_escape(%{rest: [?0, d | _]} = st, _where) when d in ?0..?9,
    do: fail(st, "an octal escape, which ECMA-262 does not read under `u`")

  defp class_escape(%{rest: [?0 | rest]} = st, _where), do: {{:cp, 0}, advance(st, rest, 1)}

  defp class_escape(%{rest: [?x, a, b | rest]} = st, _where) do
    case hex([a, b]) do
      nil -> fail(st, "a `\\x` without two hexadecimal digits (`\\x{...}` is not ECMA-262's)")
      cp -> {{:cp, cp}, advance(st, rest, 3)}
    end
  end

  defp class_escape(%{rest: [?u | _]} = st, _where) do
    {cp, st} = unicode_escape(st)
    {{:cp, cp}, st}
  end

  defp class_escape(%{rest: [?b | rest]} = st, :inside), do: {{:cp, 0x08}, advance(st, rest, 1)}
  defp class_escape(%{rest: [?- | rest]} = st, :inside), do: {{:cp, ?-}, advance(st, rest, 1)}

  defp class_escape(%{rest: [c | rest]} = st, _where) when c in @syntax_characters or c == ?/,
    do: {{:cp, c}, advance(st, rest, 1)}

  defp class_escape(%{rest: [d | _]} = st, :inside) when d in ?1..?9,
    do: fail(st, "a back-reference or octal escape inside a class")

  defp class_escape(%{rest: [?Q | _]} = st, _where),
    do: fail(st, "a quotation `\\Q`, which ECMA-262 does not have")

  defp class_escape(%{rest: [c | _]} = st, _where) when c in ~c"AzZGKRXhHVNCeaEgo",
    do: fail(st, "an escape `\\#{[c]}`, which ECMA-262 does not have")

  defp class_escape(%{rest: [c | _]} = st, _where),
    do: fail(st, "an escape `\\#{[c]}`, which ECMA-262 does not read under `u`")

  defp class_escape(%{rest: []} = st, _where), do: fail(st, "a `\\` at the end of the pattern")

  # `\uXXXX` (a lead and a trail surrogate written as two are one code point), `\u{...}`.
  defp unicode_escape(%{rest: [?u, ?{ | rest]} = st) do
    {hexes, after_hex} = Enum.split_while(rest, &(hex([&1]) != nil))

    case after_hex do
      [?} | rest] when hexes != [] ->
        cp = hex(hexes)
        if cp > @max_code_point, do: fail(st, "a code point above U+10FFFF")
        {cp, advance(st, rest, 3 + length(hexes))}

      _ ->
        fail(st, "a `\\u{` that is not a code point in braces")
    end
  end

  defp unicode_escape(%{rest: [?u, a, b, c, d | rest]} = st) do
    case hex([a, b, c, d]) do
      nil ->
        fail(st, "a `\\u` without four hexadecimal digits")

      lead when lead in 0xD800..0xDBFF ->
        pair(lead, rest, st)

      cp ->
        {cp, advance(st, rest, 5)}
    end
  end

  defp unicode_escape(st), do: fail(st, "a `\\u` without four hexadecimal digits")

  # A lead surrogate followed by `\u` and a trail surrogate is one code point; alone, it is
  # itself.
  defp pair(lead, [?\\, ?u, e, f, g, h | rest2] = rest, st) do
    case hex([e, f, g, h]) do
      trail when is_integer(trail) and trail in 0xDC00..0xDFFF ->
        {0x10000 + (lead - 0xD800) * 0x400 + (trail - 0xDC00), advance(st, rest2, 11)}

      _ ->
        {lead, advance(st, rest, 5)}
    end
  end

  defp pair(lead, rest, st), do: {lead, advance(st, rest, 5)}

  defp hex(chars) do
    if chars != [] and Enum.all?(chars, &(&1 in ?0..?9 or &1 in ?a..?f or &1 in ?A..?F)),
      do: Enum.reduce(chars, 0, &(&2 * 16 + digit(&1))),
      else: nil
  end

  defp digit(c) when c in ?0..?9, do: c - ?0
  defp digit(c) when c in ?a..?f, do: c - ?a + 10
  defp digit(c), do: c - ?A + 10

  # `\p{Name}`, `\p{Name=Value}`: the names ECMA-262 reads, case and spelling exact.
  defp property(st, at) do
    case Enum.split_while(st.rest, &(&1 != ?} and &1 != ?])) do
      {text, [?} | rest]} -> {property_named(text, at), advance(st, rest, length(text) + 1)}
      _ -> throw({:ecma, at, "a `\\p{` that is not closed"})
    end
  end

  defp property_named(text, at) do
    key = property_key(String.split(List.to_string(text), "="))

    cond do
      is_map_key(@property_refused, key) ->
        throw({:ecma, at, "a property `\\p{#{text}}`: #{@property_refused[key]}"})

      is_map_key(@property_names, key) ->
        @property_names[key]

      true ->
        throw({:ecma, at, "a property `\\p{#{text}}`, which ECMA-262 does not name"})
    end
  end

  defp property_key([lone]),
    do: if(is_map_key(@property_names, {:gc, lone}), do: {:gc, lone}, else: {:binary, lone})

  defp property_key([k, v]) when k in ["General_Category", "gc"], do: {:gc, v}
  defp property_key([k, v]) when k in ["Script", "sc"], do: {:sc, v}
  defp property_key([k, v]) when k in ["Script_Extensions", "scx"], do: {:scx, v}
  defp property_key(_other), do: :none

  # A group's name: ECMA-262's identifier (ID_Start, `$` or `_`, then ID_Continue, `$`,
  # ZWNJ or ZWJ), each character written or as a `\u` escape.
  defp group_name(st), do: group_name(st, [])

  defp group_name(%{rest: [?> | rest]} = st, acc) when acc != [],
    do: {acc |> Enum.reverse() |> List.to_string(), advance(st, rest, 1)}

  defp group_name(%{rest: [?\\ | [?u | _] = rest]} = st, acc) do
    {cp, st2} = unicode_escape(advance(st, rest, 1))
    name_char(st, cp, acc)
    group_name(st2, [cp | acc])
  end

  defp group_name(%{rest: [c | rest]} = st, acc) do
    name_char(st, c, acc)
    group_name(advance(st, rest, 1), [c | acc])
  end

  defp group_name(st, _acc), do: fail(st, "a group name that is not closed by `>`")

  defp name_char(st, c, acc) do
    ok =
      c in [?$, ?_] or (acc != [] and c in [0x200C, 0x200D]) or
        (c not in 0xD800..0xDFFF and
           Regex.match?(
             if(acc == [], do: ~r/\A\p{ID_Start}\z/u, else: ~r/\A\p{ID_Continue}\z/u),
             <<c::utf8>>
           ))

    ok || fail(st, "a group name that is not an identifier")
  end

  # Classes.
  defp class(%{rest: [?^ | rest]} = st), do: class_items(advance(st, rest, 1), :none_of, [], [])
  defp class(st), do: class_items(st, :any_of, [], [])

  defp class_items(%{rest: [?] | rest]} = st, kind, ranges, props),
    do: {class_set(kind, ranges, props), advance(st, rest, 1)}

  defp class_items(%{rest: []} = st, _kind, _ranges, _props),
    do: fail(st, "a class that is not closed")

  defp class_items(st, kind, ranges, props) do
    {first, st} = class_atom(st)

    case st.rest do
      [?- | [c | _] = rest] when c != ?] ->
        {last, st2} = class_atom(advance(st, rest, 1))

        case {first, last} do
          {{:cp, a}, {:cp, b}} when a <= b -> class_items(st2, kind, [{a, b} | ranges], props)
          {{:cp, _}, {:cp, _}} -> fail(st, "a range in a class whose ends are out of order")
          _ -> fail(st, "a range in a class with a class escape at one end")
        end

      _ ->
        case first do
          {:cp, a} ->
            class_items(st, kind, [{a, a} | ranges], props)

          {:set, set_kind, set_ranges, set_props} ->
            class_items(st, kind, member(set_kind, set_ranges, ranges), set_props ++ props)
        end
    end
  end

  defp member(:any_of, set_ranges, ranges), do: set_ranges ++ ranges
  defp member(:none_of, set_ranges, ranges), do: complement(set_ranges) ++ ranges

  defp class_atom(%{rest: [?\\ | rest]} = st), do: class_escape(advance(st, rest, 1), :inside)
  defp class_atom(%{rest: [?[, ?: | _]} = st), do: class_posix(st)
  defp class_atom(%{rest: [c | rest]} = st), do: {{:cp, c}, advance(st, rest, 1)}

  # `[[:alpha:]]` is a class of `[`, `:`, letters and `:` followed by a lone `]` in
  # ECMA-262, which `u` refuses; named here for what it was meant to be.
  defp class_posix(%{rest: [?[ | [?: | name] = rest]} = st) do
    case Enum.split_while(name, &(&1 in ?a..?z or &1 == ?^)) do
      {[_ | _], [?:, ?], ?] | _]} ->
        fail(st, "a POSIX class `[:...:]`, which ECMA-262 does not have")

      _ ->
        {{:cp, ?[}, advance(st, rest, 1)}
    end
  end

  defp class_set(kind, ranges, props), do: {:set, kind, normalize(ranges), props}

  # ---------------------------------------------------------------------------------------
  # Back-references whose meaning differs (see the top of this module).

  defp check_references(tree) do
    {groups, refs} = walk(tree, %{repeat: false, behind: false, open: []}, {%{}, []})

    Enum.each(refs, fn {n, at, ctx} ->
      group = Map.fetch!(groups, n)

      cond do
        ctx.behind or group.behind ->
          throw(
            {:ecma, at,
             "a back-reference into or inside a lookbehind, which ECMA-262 reads right to left and this runtime's library does not"}
          )

        n in ctx.open ->
          throw({:ecma, at, "a back-reference inside the group it names"})

        group.repeat ->
          throw(
            {:ecma, at,
             "a back-reference to a group inside a repeated atom, whose capture ECMA-262 clears at each repetition and this runtime's library does not"}
          )

        true ->
          :ok
      end
    end)
  end

  defp walk({:alt, seqs}, ctx, acc),
    do: Enum.reduce(seqs, acc, fn seq, acc -> Enum.reduce(seq, acc, &walk(&1, ctx, &2)) end)

  defp walk({:paren, {:capture, n}, inner}, ctx, {groups, refs}) do
    groups = Map.put(groups, n, %{repeat: ctx.repeat, behind: ctx.behind})
    walk(inner, %{ctx | open: [n | ctx.open]}, {groups, refs})
  end

  defp walk({:paren, {:look, :behind, _}, inner}, ctx, acc),
    do: walk(inner, %{ctx | behind: true}, acc)

  defp walk({:paren, _kind, inner}, ctx, acc), do: walk(inner, ctx, acc)

  defp walk({:quant, atom, _min, max, _lazy}, ctx, acc),
    do: walk(atom, %{ctx | repeat: ctx.repeat or max == :infinity or max > 1}, acc)

  defp walk({:ref, n, at}, ctx, {groups, refs}), do: {groups, [{n, at, ctx} | refs]}
  defp walk(_leaf, _ctx, acc), do: acc

  # ---------------------------------------------------------------------------------------
  # Writing out.

  defp emit({:alt, seqs}),
    do: Enum.intersperse(Enum.map(seqs, &Enum.map(&1, fn t -> emit(t) end)), "|")

  defp emit({:char, c}) when c in 0xD800..0xDFFF, do: "(?:(?!))"
  defp emit({:char, c}) when c in ?a..?z or c in ?A..?Z or c in ?0..?9, do: <<c>>
  defp emit({:char, c}), do: code_point(c)
  defp emit({:assert, :start}), do: "^"
  defp emit({:assert, :end}), do: "$"
  defp emit({:assert, :word}), do: "\\b"
  defp emit({:assert, :not_word}), do: "\\B"
  defp emit({:paren, {:capture, _n}, inner}), do: ["(", emit(inner), ")"]
  defp emit({:paren, :plain, inner}), do: ["(?:", emit(inner), ")"]
  defp emit({:paren, {:look, :ahead, true}, inner}), do: ["(?=", emit(inner), ")"]
  defp emit({:paren, {:look, :ahead, false}, inner}), do: ["(?!", emit(inner), ")"]
  defp emit({:paren, {:look, :behind, true}, inner}), do: ["(?<=", emit(inner), ")"]
  defp emit({:paren, {:look, :behind, false}, inner}), do: ["(?<!", emit(inner), ")"]

  defp emit({:ref, n, _at}),
    do: ["(?(", Integer.to_string(n), ")\\g{", Integer.to_string(n), "}|)"]

  defp emit({:quant, atom, min, max, lazy}) do
    count =
      case {min, max} do
        {0, :infinity} -> "*"
        {1, :infinity} -> "+"
        {0, 1} -> "?"
        {n, :infinity} -> "{#{n},}"
        {n, n} -> "{#{n}}"
        {n, m} -> "{#{n},#{m}}"
      end

    [emit(atom), count, if(lazy, do: "?", else: "")]
  end

  defp emit({:set, :any_of, ranges, []}), do: class_text(ranges)
  defp emit({:set, :none_of, ranges, []}), do: class_text(complement(ranges))

  # A class holding a property is one class of the library's, `\\p{...}` inside it as outside,
  # so it matches one code point as the class does and, repeated, holds no memory for each
  # repetition (a group does: `(?:\\p{L})*` met the frame bound where `\\p{L}*` does not). A
  # negated one matches any code point in neither: under UTF the library's subject holds no
  # surrogate, so the complement is ECMA-262's.
  defp emit({:set, :any_of, ranges, props}),
    do: ["[", range_text(ranges), Enum.map(props, &property_text/1), "]"]

  defp emit({:set, :none_of, ranges, props}),
    do: ["[^", range_text(ranges), Enum.map(props, &property_text/1), "]"]

  defp property_text({true, name}), do: ["\\p{", name, "}"]
  defp property_text({false, name}), do: ["\\P{", name, "}"]

  defp class_text([]), do: "(?:(?!))"

  defp class_text(ranges), do: ["[", range_text(ranges), "]"]

  defp range_text(ranges) do
    Enum.map(ranges, fn
      {a, a} -> code_point(a)
      {a, b} -> [code_point(a), "-", code_point(b)]
    end)
  end

  defp code_point(c), do: ["\\x{", Integer.to_string(c, 16), "}"]

  # Sorted, merged, without the surrogates (no UTF-8 string holds one).
  defp normalize(ranges) do
    {lo, hi} = @surrogates

    ranges
    |> Enum.flat_map(&without_surrogates(&1, lo, hi))
    |> Enum.sort()
    |> Enum.reduce([], fn
      {a, b}, [{pa, pb} | acc] when a <= pb + 1 -> [{pa, max(b, pb)} | acc]
      r, acc -> [r | acc]
    end)
    |> Enum.reverse()
  end

  defp without_surrogates({a, b}, lo, hi) when b < lo or a > hi, do: [{a, b}]

  defp without_surrogates({a, b}, lo, hi),
    do: Enum.reject([{a, lo - 1}, {hi + 1, b}], fn {x, y} -> x > y end)

  defp complement(ranges) do
    {gaps, next} =
      Enum.reduce(normalize(ranges), {[], 0}, fn {a, b}, {acc, next} ->
        {if(a > next, do: [{next, a - 1} | acc], else: acc), b + 1}
      end)

    gaps = if next <= @max_code_point, do: [{next, @max_code_point} | gaps], else: gaps
    normalize(Enum.reverse(gaps))
  end

  defp advance(st, rest, n), do: %{st | rest: rest, at: st.at + n}

  defp fail(st, what), do: throw({:ecma, st.at, what})
end
