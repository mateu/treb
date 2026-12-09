use strict;
use warnings;
use utf8;
use Test::More;

use Bot::IRCText qw(decode_irc_text);

# Octets exactly as POE::Component::IRC delivers them. The Ogham line is what
# phschafft sent in #ai on 2026-12-09 ("ELLO BURTBOT" between feather marks,
# with U+1680 OGHAM SPACE MARK between the words).
my $ogham_octets = "\xe1\x9a\x9b\xe1\x9a\x93\xe1\x9a\x82\xe1\x9a\x82\xe1\x9a\x91\xe1\x9a\x80"
                 . "\xe1\x9a\x81\xe1\x9a\x92\xe1\x9a\x8f\xe1\x9a\x88\xe1\x9a\x81\xe1\x9a\x91\xe1\x9a\x88\xe1\x9a\x9c";
my $ogham = "\x{169B}\x{1693}\x{1682}\x{1682}\x{1691}\x{1680}\x{1681}\x{1692}\x{168F}\x{1688}\x{1681}\x{1691}\x{1688}\x{169C}";

is(decode_irc_text(undef), undef, 'undef passes through');
is(decode_irc_text(''), '', 'empty string passes through');
is(decode_irc_text('time: please'), 'time: please', 'ASCII is unchanged');

is(decode_irc_text($ogham_octets), $ogham, 'UTF-8 Ogham decodes to the 14 sent characters');
is(length decode_irc_text($ogham_octets), 14, 'one character per Ogham codepoint, not three');
unlike(decode_irc_text($ogham_octets), qr/[\x{80}-\x{9f}]/, 'no C1 control characters survive');

is(decode_irc_text("caf\xc3\xa9"), 'café', 'UTF-8 accented text decodes');
is(decode_irc_text("caf\xe9"), 'café', 'CP1252 text from an older client still decodes');
is(decode_irc_text("it\x92s"), "it\x{2019}s", 'CP1252 punctuation maps to its real character');
is(decode_irc_text("hi \xf0\x9f\x98\x80"), "hi \x{1F600}", 'UTF-8 emoji decodes');

is(decode_irc_text($ogham), $ogham, 'already-decoded text is never decoded twice');

done_testing;
