use strict;
use warnings;
use utf8;
use Test::More;

binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

require './treb.pl';

{
    package TestMcpUnicodeBot;
    our @ISA = ('Bot::HouseBot');

    sub new { bless { infos => [] }, shift }
    sub _mcp_tool_logging_enabled { 1 }
    sub info { push @{ $_[0]{infos} }, $_[1]; return 1 }
}

{
    package TestMcpTool;
    sub new { bless {}, shift }
    sub text_result { return $_[1] }
}

my $bot = TestMcpUnicodeBot->new;
my $server = $bot->_build_mcp_server;
ok($server, 'built mcp server');

my ($lookup_tool) = grep { $_->{name} && $_->{name} eq 'unicode_lookup' } @{ $server->{tools} || [] };
ok($lookup_tool, 'unicode_lookup tool registered');

my $tool = TestMcpTool->new;
sub lookup { return $lookup_tool->{code}->($tool, {@_}) }

# phschafft's greeting in #ai on 2026-12-09: "ELLO BURTBOT" in Ogham between
# feather marks, with U+1680 OGHAM SPACE MARK between the words.
my $ogham = "\x{169B}\x{1693}\x{1682}\x{1682}\x{1691}\x{1680}\x{1681}\x{1692}\x{168F}\x{1688}\x{1681}\x{1691}\x{1688}\x{169C}";
my $ogham_codepoints = 'U+169B, U+1693, U+1682, U+1682, U+1691, U+1680, U+1681, U+1692, U+168F, U+1688, U+1681, U+1691, U+1688, U+169C';
my @ogham_names = (
    'OGHAM FEATHER MARK', 'OGHAM LETTER EADHADH', 'OGHAM LETTER LUIS', 'OGHAM LETTER LUIS', 'OGHAM LETTER ONN',
    'OGHAM SPACE MARK', 'OGHAM LETTER BEITH', 'OGHAM LETTER UR', 'OGHAM LETTER RUIS', 'OGHAM LETTER TINNE',
    'OGHAM LETTER BEITH', 'OGHAM LETTER ONN', 'OGHAM LETTER TINNE', 'OGHAM REVERSED FEATHER MARK',
);
my $no_raw = qr/[\p{Cc}\p{Cf}\p{Cs}\p{Co}\p{Cn}\p{Zl}\p{Zp}]/;

# The Unicode version misses are checked against (#116 D-5).
my $as_of = Bot::Runtime::UnicodeLookup::as_of_version();

subtest 'AC-1: description steers the model away from recall' => sub {
    my $description = $lookup_tool->{description} || '';
    like($description, qr/instead of recalling code points, character names, scripts/i, 'tells the model not to recall');
    like($description, qr/U\+169B/, 'names the code point form that prompted it');
    is_deeply([sort keys %{ $lookup_tool->{input_schema}{properties} || {} }], [qw(codepoints name text)], 'three inputs');
    like($description, qr/\Qcovering Unicode $as_of. \E/, 'says which Unicode version it covers (116/AC-7)');
    local $Bot::Runtime::UnicodeLookup::PERL_UNICODE = '19.0.0';
    my ($rebuilt) = grep { $_->{name} eq 'unicode_lookup' } @{ Bot::Runtime::MCPServer::_tool_specs(self => $bot) };
    like($rebuilt->{description}, qr/\Qcovering Unicode 19.0. \E/, 'the version comes from the lookup module, not from the description text');
};

subtest 'AC-2: text gives one exact line per character' => sub {
    my @lines = split /\n/, lookup(text => $ogham);
    is(scalar @lines, 14, 'one line per Ogham character');
    is_deeply([map { / ([A-Z][A-Z0-9 -]*?) \(script / ? $1 : $_ } @lines], \@ogham_names, 'exact official names in order');
    is($lines[1], "U+1693 \x{1693} OGHAM LETTER EADHADH (script Ogham, block Ogham, category Lo)", 'code point, character, name, script, block and category');
    is($lines[5], "U+1680 \x{1680} OGHAM SPACE MARK (script Ogham, block Ogham, category Zs)", 'the word gap is the Ogham space mark');
    is(lookup(text => "\x{00A0}"), 'U+00A0 ' . "\x{00A0}" . ' NO-BREAK SPACE (script Common, block Latin-1 Supplement, category Zs)', 'a lone space character is identified, not rejected');
    is(lookup(text => "e\x{301}"), "U+0065 e LATIN SMALL LETTER E (script Latin, block Basic Latin, category Ll)\nU+0301 \x{25CC}\x{301} COMBINING ACUTE ACCENT (script Inherited, block Combining Diacritical Marks, category Mn)", 'combining mark shown on a dotted circle');
};

subtest 'AC-3: codepoints accepts U+, u+ and 0x and reports bad items alone' => sub {
    is(lookup(codepoints => $ogham_codepoints), lookup(text => $ogham), "phschafft's code points match his characters");
    is(lookup(codepoints => "u+1686;0x1F600\n0X41"), join("\n",
        "U+1686 \x{1686} OGHAM LETTER UATH (script Ogham, block Ogham, category Lo)",
        "U+1F600 \x{1F600} GRINNING FACE (script Common, block Emoticons, category So)",
        'U+0041 A LATIN CAPITAL LETTER A (script Latin, block Basic Latin, category Lu)',
    ), 'lowercase u+, 0x and 0X forms with mixed separators');
    my @lines = split /\n/, lookup(codepoints => 'U+D800, U+110000, banana, 1686, U+1686');
    is(scalar @lines, 5, 'every item gets its own line');
    is($lines[0], 'U+D800 <surrogate> (block High Surrogates; not a character on its own)', 'surrogate reported');
    is($lines[1], 'U+110000 is above U+10FFFF, the last Unicode code point', 'beyond Unicode reported');
    is($lines[2], 'banana is not a code point (use forms like U+169B or 0x169B)', 'malformed item reported');
    is($lines[3], '1686 is not a code point (use forms like U+169B or 0x169B)', 'bare hex needs a prefix');
    like($lines[4], qr/\AU\+1686 \x{1686} OGHAM LETTER UATH /, 'good item after bad ones still answered');
    is(lookup(codepoints => 'U+000000041'), lookup(codepoints => 'U+0041'), 'leading zeros of any length are fine');
    is(lookup(codepoints => 'U+000110000 0x1234567'), "U+000110000 is above U+10FFFF, the last Unicode code point\n0x1234567 is above U+10FFFF, the last Unicode code point", 'long values are out of range, not malformed');
    is(lookup(codepoints => 'U+'), 'U+ is not a code point (use forms like U+169B or 0x169B)', 'a prefix alone is malformed');
};

subtest 'AC-4: name finds the character, case-insensitively' => sub {
    is(lookup(name => 'ogham letter uath'), "U+1686 \x{1686} OGHAM LETTER UATH (script Ogham, block Ogham, category Lo)", 'lowercase name');
    is(lookup(name => '  Ogham   Letter  Uath '), lookup(name => 'OGHAM LETTER UATH'), 'surrounding and repeated spaces ignored');
    is(lookup(name => 'OGHAM LETTER HOBBIT'), qq{No character is named "OGHAM LETTER HOBBIT" as of Unicode $as_of.}, 'unknown name says so, with the version checked');
    is(lookup(name => "\x{3}BEL"), qq{No character is named "\x{FFFD}BEL" as of Unicode $as_of.}, 'an unknown name is echoed without its control character');
    is(length(lookup(name => 'Q' x 300)), length(qq{No character is named "" as of Unicode $as_of.}) + 83, 'a long unknown name is cut to 80 characters');
    is(lookup(name => 'LATIN CAPITAL LETTER A WITH MACRON AND GRAVE'), '"LATIN CAPITAL LETTER A WITH MACRON AND GRAVE" names a sequence of 2 characters, not a single character.', 'a named sequence is not a character name');
    is(lookup(name => 'u+1686'), '"u+1686" is a code point, not a name; pass it as codepoints.', 'a code point given as a name points to codepoints');
};

subtest 'AC-5: no raw control, format, surrogate, private-use or unassigned output' => sub {
    my $out = lookup(codepoints => 'U+0003 U+0001 U+009A U+200B U+202E U+E000 U+0378 U+FDD0 U+2028 U+1F600');
    unlike($out =~ s/\n//gr, $no_raw, 'only safe characters besides line breaks');
    my @lines = split /\n/, $out;
    is($lines[0], 'U+0003 END OF TEXT (script Common, block Basic Latin, category Cc)', 'IRC colour code named, not sent');
    is($lines[2], 'U+009A SINGLE CHARACTER INTRODUCER (script Common, block Latin-1 Supplement, category Cc)', 'C1 control named');
    is($lines[3], 'U+200B ZERO WIDTH SPACE (script Common, block General Punctuation, category Cf)', 'invisible format character named');
    is($lines[5], 'U+E000 <private use> (script Unknown, block Private Use Area, category Co)', 'private use labelled');
    is($lines[6], "U+0378 <unassigned as of Unicode $as_of> (block Greek and Coptic)", 'unassigned labelled with the version checked');
    is($lines[7], 'U+FDD0 <noncharacter> (block Arabic Presentation Forms-A)', 'noncharacter labelled');
    is($lines[9], "U+1F600 \x{1F600} GRINNING FACE (script Common, block Emoticons, category So)", 'non-BMP character shown');

    my $text_out = lookup(text => "a\x{3}4\x{200B}\x{1F600}");
    unlike($text_out =~ s/\n//gr, $no_raw, 'raw controls in text are named, not echoed');
    is(scalar(split /\n/, $text_out), 5, 'one line each, astral character included');
    unlike(lookup(codepoints => "\x{3}U+41\x{202E}"), $no_raw, 'a bad item label is cleaned before it is echoed');
};

subtest 'AC-6: 64 items per call, usage hint when the request is empty' => sub {
    my @many = split /\n/, lookup(codepoints => join ' ', map { sprintf 'U+%04X', 0x41 + $_ } 0 .. 69);
    is(scalar @many, 65, '64 lines plus a note');
    is($many[-1], '(6 more not shown; the limit is 64 per call.)', 'note says how many were dropped');
    my @long = split /\n/, lookup(text => 'x' x 100);
    is($long[-1], '(36 more not shown; the limit is 64 per call.)', 'long text is cut too');
    my $usage = qr/\Aunicode_lookup needs exactly one of: text/;
    like(lookup(), $usage, 'no input');
    like(lookup(text => ''), $usage, 'empty text');
    like(lookup(codepoints => ' , ;'), $usage, 'separators only');
    like(lookup(text => 'x', name => 'LATIN SMALL LETTER X'), $usage, 'two inputs at once');
    is(lookup(text => '', codepoints => 'U+0041', name => ''), lookup(codepoints => 'U+0041'), 'empty sibling inputs are ignored');
    is(lookup(text => 'A', codepoints => '  '), lookup(text => 'A'), 'blank code points beside text are ignored');
};

# MCP::Server checks arguments against the input schema before the callback runs.
subtest 'the input schema admits the calls the tests make' => sub {
    ok(!$lookup_tool->validate_input({ text => $ogham }), 'text string');
    ok(!$lookup_tool->validate_input({ codepoints => $ogham_codepoints }), 'codepoints string');
    ok(!$lookup_tool->validate_input({ text => '', codepoints => 'U+0041', name => '' }), 'empty siblings');
    ok(!$lookup_tool->validate_input({}), 'no arguments, which reach the usage hint');
    ok($lookup_tool->validate_input({ codepoints => ['U+1686'] }), 'a list is refused before the callback');
};

subtest 'AC-7 support: each call is logged' => sub {
    $bot->{infos} = [];
    lookup(codepoints => 'U+1686, U+1687');
    is_deeply($bot->{infos}, ['MCP unicode_lookup called (codepoints) => 2 line(s)'], 'log line names the input and the result size');
};

# #116: characters added after Perl's Unicode 15.0 tables come from the
# generated Additions table, in the same line format. One per version and per
# kind of name; pattern names are the prefix plus the code point.
my %newer = (
    0x2EBF0 => "U+2EBF0 \x{2EBF0} CJK UNIFIED IDEOGRAPH-2EBF0 (script Han, block CJK Unified Ideographs Extension I, category Lo)",
    0x1FAE9 => "U+1FAE9 \x{1FAE9} FACE WITH BAGS UNDER EYES (script Common, block Symbols and Pictographs Extended-A, category So)",
    0x13460 => "U+13460 \x{13460} EGYPTIAN HIEROGLYPH-13460 (script Egyptian_hieroglyphs, block Egyptian Hieroglyphs Extended-A, category Lo)",
    0x10D69 => "U+10D69 \x{25CC}\x{10D69} GARAY VOWEL SIGN E (script Garay, block Garay, category Mn)",
    0x1FAEA => "U+1FAEA \x{1FAEA} DISTORTED FACE (script Common, block Symbols and Pictographs Extended-A, category So)",
    0x323B0 => "U+323B0 \x{323B0} CJK UNIFIED IDEOGRAPH-323B0 (script Han, block CJK Unified Ideographs Extension J, category Lo)",
    0x1FADD => "U+1FADD \x{1FADD} PICKLE (script Common, block Symbols and Pictographs Extended-A, category So)",
    0x3D000 => "U+3D000 \x{3D000} SMALL SEAL CHARACTER-3D000 (script Seal, block Seal, category Lo)",
);
my @newer = sort { $a <=> $b } keys %newer;

subtest '116/AC-1: characters added after Unicode 15.0, by code point and by text' => sub {
    is(lookup(codepoints => join ' ', map { sprintf 'U+%04X', $_ } @newer), join("\n", @newer{@newer}), 'one exact line each, 15.1 through 18.0');
    is(lookup(text => join '', map { chr } @newer), join("\n", @newer{@newer}), 'the same characters sent as text');
};

subtest '116/AC-2: name mode finds newer characters' => sub {
    is(lookup(name => 'pickle'), $newer{0x1FADD}, 'an individually named character, case-insensitively');
    is(lookup(name => 'CJK UNIFIED IDEOGRAPH-323B0'), $newer{0x323B0}, 'a pattern name');
    is(lookup(name => 'small seal character-3d000'), $newer{0x3D000}, 'a pattern name in lower case');
    is(lookup(name => 'CJK UNIFIED IDEOGRAPH-2EE5E'), qq{No character is named "CJK UNIFIED IDEOGRAPH-2EE5E" as of Unicode $as_of.}, 'one past the end of Extension I is not a character');
    is(lookup(name => 'CJK UNIFIED IDEOGRAPH-0323B0'), qq{No character is named "CJK UNIFIED IDEOGRAPH-0323B0" as of Unicode $as_of.}, 'a zero-padded code point is not the name, as in Perl');
    is(lookup(name => 'SMALL SEAL CHARACTER-323B0'), qq{No character is named "SMALL SEAL CHARACTER-323B0" as of Unicode $as_of.}, 'a prefix names only code points in its own runs');
};

subtest '116/AC-3: misses name the Unicode version checked' => sub {
    is(lookup(codepoints => 'U+2EE5E'), "U+2EE5E <unassigned as of Unicode $as_of> (block CJK Unified Ideographs Extension I)", 'the block of a code point in a block newer than Perl comes from the table');
    my $as_of_with = sub { local $Bot::Runtime::UnicodeLookup::PERL_UNICODE = shift; return Bot::Runtime::UnicodeLookup::as_of_version() };
    is($as_of_with->('14.0.0'), '14.0', 'perl older than the baseline: only its own version is vouched for');
    is($as_of_with->('15.0.0'), '18.0', 'perl at the baseline: the table version');
    is($as_of_with->('17.0.0'), '18.0', 'perl between the baseline and the table: the table version');
    is($as_of_with->('19.0.0'), '19.0', 'perl newer than the table: its own version');
    local $Bot::Runtime::UnicodeLookup::PERL_UNICODE = '14.0.0';
    is(lookup(codepoints => 'U+0378'), 'U+0378 <unassigned as of Unicode 14.0> (block Greek and Coptic)', 'the message uses the rule');
};

subtest '116/AC-4: the table spells names the way Perl does' => sub {
    my $table = Bot::Runtime::UnicodeLookup::_additions();
    my %perl_script = map { lc($_) => $_ } keys %{ Unicode::UCD::charscripts() };
    my %table_script = map { $_->{script} => 1 } values(%{ $table->{chars} }), @{ $table->{runs} };
    my @shared = grep { $perl_script{ lc $_ } } sort keys %table_script;
    cmp_ok(scalar @shared, '>=', 5, 'the table uses scripts Perl knows: ' . join(', ', @shared));
    is_deeply([grep { $_ ne $perl_script{ lc $_ } } @shared], [], 'each spelled exactly as Perl spells it');
    my @blocks = @{ $table->{blocks} };
    my @known_blocks = grep { Unicode::UCD::charblock($_->[0]) ne 'No_Block' } @blocks;
    cmp_ok(scalar @known_blocks, '>', 300, 'the table lists blocks Perl knows');
    is_deeply([map { $_->[2] } grep { Unicode::UCD::charblock($_->[0]) ne $_->[2] || Unicode::UCD::charblock($_->[1]) ne $_->[2] } @known_blocks], [], 'each with Perl\'s name at both ends');
    is_deeply([grep { $blocks[$_][0] > $blocks[$_][1] || ($_ && $blocks[$_ - 1][1] >= $blocks[$_][0]) } 0 .. $#blocks], [], 'blocks are in order and do not overlap');
    my $table_block = sub { my ($cp) = @_; my ($b) = grep { $cp >= $_->[0] && $cp <= $_->[1] } @blocks; return $b ? $b->[2] : 'No_Block' };
    my @stored = ((sort { $a <=> $b } keys %{ $table->{chars} }), map { ($_->{first}, $_->{last}) } @{ $table->{runs} });
    is_deeply([map { sprintf 'U+%04X', $_ } grep { $table_block->($_) eq 'No_Block' } @stored], [], 'every stored character lies in a stored block');
    # On a perl whose own tables know some of these characters, the two must agree on every field of the line.
    my $compared = 0;
    for my $cp (@stored) {
        my $info = Unicode::UCD::charinfo($cp) or next;
        $compared++;
        my $added = Bot::Runtime::UnicodeLookup::_added_char($cp);
        is(join('|', @{$added}{qw(name category script)}, $table_block->($cp)),
           join('|', charnames::viacode($cp), $info->{category}, Unicode::UCD::charscript($cp), Unicode::UCD::charblock($cp)),
           sprintf('U+%04X: the table agrees with Perl', $cp));
    }
    note("characters that Perl $Bot::Runtime::UnicodeLookup::PERL_UNICODE also knows: $compared");
};

subtest '116/AC-6: the table matches its header' => sub {
    no warnings 'once';
    is($Bot::Runtime::UnicodeLookup::Additions::UNICODE_VERSION, '18.0.0', 'Unicode version');
    is($Bot::Runtime::UnicodeLookup::Additions::BASELINE, '15.0', 'baseline');
    is($Bot::Runtime::UnicodeLookup::Additions::SOURCE, 'https://www.unicode.org/Public/18.0.0/ucd/', 'source');
    my %sha = %Bot::Runtime::UnicodeLookup::Additions::SHA256;
    is_deeply([sort keys %sha], [qw(Blocks.txt DerivedAge.txt NameAliases.txt ReadMe.txt Scripts.txt UnicodeData.txt extracted/DerivedName.txt)], 'a checksum for every input file, keyed by its path under the source URL');
    is_deeply([grep { !/\A[0-9a-f]{64}\z/ } values %sha], [], 'each a SHA-256');
    my $table = Bot::Runtime::UnicodeLookup::_additions();
    my $run_cps = 0;
    $run_cps += $_->{last} - $_->{first} + 1 for @{ $table->{runs} };
    is_deeply(
        { named => scalar(keys %{ $table->{chars} }), runs => scalar @{ $table->{runs} }, run_code_points => $run_cps, blocks => scalar @{ $table->{blocks} } },
        \%Bot::Runtime::UnicodeLookup::Additions::COUNTS,
        'parsed records match the header counts',
    );
    is(keys(%{ $table->{chars} }) + $run_cps, 23_622, 'every character added in 15.1 through 18.0');
    is(scalar keys %{ $table->{names} }, scalar keys %{ $table->{chars} }, 'no two characters share a name');
};

done_testing;
