use strict;
use warnings;
use Test::More;
use lib 'lib';
use Bot::IRCIdentity qw(irc_allowlist irc_allowed);

# A nick is whatever a client claims. The server vouches for the user@host of a
# message prefix, so an allowlist entry can pin a nick to it.

subtest 'entries are nicks, optionally pinned to user@host' => sub {
  is_deeply(irc_allowlist(undef), [], 'no list names nobody');
  is_deeply(irc_allowlist(' , ,'), [], 'an empty list names nobody');
  is_deeply(
    irc_allowlist(' MaTeU , Other[x]!~U@Host.Example.NET,third!*@*.example.org '),
    [ { nick => 'mateu', mask => undef }, { nick => 'other{x}', mask => '~u@host.example.net' },
      { nick => 'third', mask => '*@*.example.org' } ],
    'nicks are folded and masks lowercased');
  is_deeply(irc_allowlist('A^B', 'ascii'), [ { nick => 'a^b', mask => undef } ], 'the casemapping is honoured');

  for my $bad ('mateu!', 'mateu!host.example', 'mateu!user@', 'mateu!@host', 'mateu!a@b@c', 'mateu!a b@c',
               '!user@host', 'ma teu', 'mateu!user@host!again', 'mateu@host', 'm' x 65) {
    ok(!eval { irc_allowlist("fine,$bad"); 1 }, "'$bad' is an error, not a silently different list");
    like($@, qr/\AAllowlist entries must be nick or nick!user\@host\n\z/, 'with a fixed message');
  }
};

subtest 'a bare nick accepts any host' => sub {
  my $list = irc_allowlist('mateu');
  ok(irc_allowed($list, 'MATEU', 'anyone@anywhere.example'), 'matches with a user@host');
  ok(irc_allowed($list, 'mateu', undef), 'and without one');
  ok(!irc_allowed($list, 'mateu_', 'anyone@anywhere.example'), 'a different nick does not match');
  ok(!irc_allowed($list, '', 'anyone@anywhere.example'), 'an empty nick does not match');
  ok(!irc_allowed($list, undef, undef), 'an undefined nick does not match');
  ok(!irc_allowed([], 'mateu', 'u@h'), 'an empty list matches nobody');
  ok(!irc_allowed(undef, 'mateu', 'u@h'), 'no list matches nobody');
};

subtest 'a mask pins the nick to its user@host' => sub {
  my $list = irc_allowlist('mateu!~hunter@home.example.net,Olaf[w]!uid?2345@*.irccloud.com');
  ok(irc_allowed($list, 'mateu', '~hunter@home.example.net'), 'exact user@host matches');
  ok(irc_allowed($list, 'Mateu', '~Hunter@HOME.example.NET'), 'case does not matter');
  ok(!irc_allowed($list, 'mateu', '~hunter@other.example.net'), 'another host does not match');
  ok(!irc_allowed($list, 'mateu', 'hunter@home.example.net'), 'another user does not match');
  ok(!irc_allowed($list, 'mateu', '~hunter@home.example.net.evil.test'), 'the match is anchored at the end');
  ok(!irc_allowed($list, 'mateu', 'x~hunter@home.example.net'), 'and at the start');
  ok(!irc_allowed($list, 'mateu', '~hunter@homeXexample.net'), 'a dot in the mask is literal');
  ok(!irc_allowed($list, 'mateu', undef), 'a masked nick needs a user@host');
  ok(!irc_allowed($list, 'mateu', ''), 'and not an empty one');

  ok(irc_allowed($list, 'olaf{w}', 'uid12345@id-12345.helmsley.irccloud.com'), '* and ? are wildcards; the nick is folded');
  ok(!irc_allowed($list, 'olaf[w]', 'uid2345@id-12345.helmsley.irccloud.com'), '? needs exactly one character');
  ok(!irc_allowed($list, 'olaf[w]', 'uid12345@irccloud.com.evil.test'), 'the host must end as the mask says');
  ok(!irc_allowed($list, 'olaf[w]', "uid12345\@x.irccloud.com\nextra"), 'nothing may follow the match');
};

subtest 'several entries for one nick are alternatives' => sub {
  my $list = irc_allowlist('mateu!*@home.example.net,mateu!*@work.example.net');
  ok(irc_allowed($list, 'mateu', 'a@home.example.net'), 'first mask');
  ok(irc_allowed($list, 'mateu', 'b@work.example.net'), 'second mask');
  ok(!irc_allowed($list, 'mateu', 'c@cafe.example.net'), 'neither');
  ok(irc_allowed(irc_allowlist('mateu!*@home.example.net,mateu'), 'mateu', 'c@cafe.example.net'), 'a bare entry still accepts any host');
};

done_testing;
