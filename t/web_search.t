use strict;
use warnings;
use Test::More;
use JSON::PP qw(encode_json);

require './treb.pl';

{
    package TestBot;
    our @ISA = ('Bot::HouseBot');

    sub new {
        my ($class) = @_;
        return bless {}, $class;
    }

    sub get_nickname { 'Squirt' }
}

my $bot = TestBot->new;

subtest 'format_search_results default limit is 3' => sub {
    my $data = {
        web => {
            results => [
                { title => 'One',   url => 'https://e/1', description => 'd1' },
                { title => 'Two',   url => 'https://e/2', description => 'd2' },
                { title => 'Three', url => 'https://e/3', description => 'd3' },
                { title => 'Four',  url => 'https://e/4', description => 'd4' },
            ],
        },
    };
    my $out = $bot->_format_search_results('test', $data);
    like($out, qr/^1\. One - https:\/\/e\/1/m, 'first result present');
    like($out, qr/^3\. Three - https:\/\/e\/3/m, 'third result present');
    unlike($out, qr/^4\. Four - https:\/\/e\/4/m, 'fourth omitted by default');
};

subtest 'format_search_results respects explicit limit and cap' => sub {
    my $data = {
        web => {
            results => [
                map +{ title => "R$_", url => "https://e/$_", description => "d$_" }, 1..6
            ],
        },
    };

    my $out2 = $bot->_format_search_results('test', $data, 2);
    like($out2, qr/^2\. R2 - https:\/\/e\/2/m, 'second present at limit 2');
    unlike($out2, qr/^3\. R3 - https:\/\/e\/3/m, 'third omitted at limit 2');

    my $out9 = $bot->_format_search_results('test', $data, 9);
    like($out9, qr/^5\. R5 - https:\/\/e\/5/m, 'fifth present after clamp');
    unlike($out9, qr/^6\. R6 - https:\/\/e\/6/m, 'sixth omitted after clamp to 5');
};

subtest 'format_search_results cleans html entities / mojibake-ish punctuation' => sub {
    binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);
    # #120: results arrive decoded from JSON, as _search_web gets them. The
    # cleanup replaces the garbled forms of an em dash, en dash, ellipsis and
    # middle dot, and the middle dot itself; real dashes and ellipses stay.
    my $data = JSON::PP::decode_json(encode_json({
        web => {
            results => [
                {
                    title => "Olaf Alders \x{B7} GitHub",
                    url => 'https://github.com/oalders',
                    description => "I&#x27;ve built stuff &amp; shared it\x{E2}\x{20AC}\x{A6}",
                },
                {
                    title => "Garbled dot \x{C2}\x{B7} here",
                    url => 'https://example.test/a',
                    description => "Latin-1 dash a\x{E2}\x{80}\x{94}b, cp1252 dash c\x{E2}\x{20AC}\x{201D}d,"
                        . " cp1252 en dash e\x{E2}\x{20AC}\x{201C}f, Latin-1 ellipsis g\x{E2}\x{80}\x{A6}",
                },
                {
                    title => "Real \x{2014} dash",
                    url => 'https://example.test/b',
                    description => "en \x{2013} dash and ellipsis\x{2026}",
                },
            ],
        },
    }));
    my $out = $bot->_format_search_results('olaf', $data, 3);
    like($out, qr/Olaf Alders\s+-\s+GitHub - https:\/\/github.com\/oalders/, 'title normalized to ASCII-ish separators');
    like($out, qr/I've built stuff & shared it\.\.\./, 'description entities and ellipsis normalized');
    is($out, join("\n",
        '1. Olaf Alders - GitHub - https://github.com/oalders',
        "   I've built stuff & shared it...",
        '2. Garbled dot - here - https://example.test/a',
        '   Latin-1 dash a - b, cp1252 dash c - d, cp1252 en dash e - f, Latin-1 ellipsis g...',
        "3. Real \x{2014} dash - https://example.test/b",
        "   en \x{2013} dash and ellipsis\x{2026}",
    ), '120/AC-4: each spelled form replaced, real dashes and ellipses kept');
};

subtest '_search_web handles missing key and empty query' => sub {
    local $ENV{BRAVE_API_KEY} = '';
    is($bot->_search_web('thing'), q{Web search isn't configured right now.}, 'missing key guarded');
    is($bot->_search_web('   '), 'Search query is empty.', 'empty query guarded');
};

subtest 'command parser supports default and explicit count syntax' => sub {
    my @cases = (
        [':search Olaf Alders', 3, 'Olaf Alders'],
        [':search 5 Olaf Alders', 5, 'Olaf Alders'],
        ['search: Olaf Alders', 3, 'Olaf Alders'],
        ['search: 2 Olaf Alders', 2, 'Olaf Alders'],
        ['search: 99 Olaf Alders', 5, 'Olaf Alders'],
    );

    for my $c (@cases) {
        my ($msg, $want_count, $want_query) = @$c;
        ok($msg =~ /^(?::search\s+|search:\s+)(.+)/i, "matches trigger: $msg");
        my $arg = $1;
        my ($count, $query) = (3, $arg);
        if ($arg =~ /^\s*(\d+)\s+(.+)\s*$/) {
            $count = $1;
            $query = $2;
        }
        $count = 1 if $count < 1;
        $count = 5 if $count > 5;
        is($count, $want_count, "count parsed for: $msg");
        is($query, $want_query, "query parsed for: $msg");
    }
};

SKIP: {
    skip 'set TREB_LIVE_WEB_TEST=1 for live Brave call', 1 unless $ENV{TREB_LIVE_WEB_TEST};

    my $orig_key = $ENV{BRAVE_API_KEY};
    skip 'BRAVE_API_KEY required for live web test', 1 unless defined $orig_key && length $orig_key;

    local $ENV{BRAVE_API_KEY} = $orig_key;
    my $query = $ENV{TREB_LIVE_WEB_QUERY} || 'Olaf Alders';
    my $out = $bot->_search_web($query, 2);
    diag("LIVE_WEB_RESULT:\n$out") if $ENV{TREB_LIVE_WEB_SHOW};
    like($out, qr/\S/, 'live web search returned non-empty output');
}

done_testing;
