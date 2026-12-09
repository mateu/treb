use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use IO::Select ();
use IO::Socket::INET ();
use JSON::PP ();
use lib 'lib';
use Bot::Runtime::WebTools qw(summarize_url);

# summarize_url fetches URLs that anyone in a channel supplies, from a host that
# can reach loopback, LAN and tailnet services. Only public IPv4 may be fetched,
# and every redirect is a new URL that gets the same check.

{ package Local::PageBot; sub new { bless {}, shift } sub _summarize_special_url { undef } }
my $bot = Local::PageBot->new;
my $refused = Bot::Runtime::WebTools::_not_public_message();
my $public = '93.184.216.34';

subtest 'only public IPv4 addresses count as public' => sub {
  my @public = qw(
    1.1.1.1 8.8.8.8 9.255.255.255 11.0.0.0 100.63.255.255 100.128.0.0 126.255.255.255 128.0.0.0
    169.253.255.255 169.255.0.0 172.15.255.255 172.32.0.0 191.255.255.255 192.0.1.0 192.0.3.0
    192.88.98.255 192.88.100.0 192.167.255.255 192.169.0.0 198.17.255.255 198.20.0.0
    198.51.99.255 198.51.101.0 203.0.112.255 203.0.114.0 223.255.255.255
  );
  my @not_public = qw(
    0.0.0.0 0.255.255.255 10.0.0.0 10.255.255.255 100.64.0.0 100.127.255.255 127.0.0.1 127.255.255.255
    169.254.0.0 169.254.169.254 172.16.0.0 172.31.255.255 192.0.0.1 192.0.2.1 192.88.99.1
    192.168.0.0 192.168.255.255 198.18.0.0 198.19.255.255 198.51.100.1 203.0.113.1
    224.0.0.0 239.255.255.255 240.0.0.0 255.255.255.255
  );
  ok(Bot::Runtime::WebTools::_is_public_ipv4($_), "$_ is public") for @public;
  ok(!Bot::Runtime::WebTools::_is_public_ipv4($_), "$_ is not public") for @not_public;
  ok(!Bot::Runtime::WebTools::_is_public_ipv4($_), "'$_' is not an address")
    for '', '1.2.3', '1.2.3.4.5', '01.2.3.4', '256.1.1.1', '::1', '2606:4700::1111', "8.8.8.8\n";
};

subtest 'a URL is rebuilt from parts that curl reads the same way' => sub {
  my %accepted = (
    'https://example.com'                 => ['https://example.com/', 'example.com', 443],
    'HTTP://Example.COM.:8080/A?b=C#frag' => ['http://example.com:8080/A?b=C', 'example.com', 8080],
    'https://example.com:443/x'           => ['https://example.com/x', 'example.com', 443],
    'http://example.com?q=1'              => ['http://example.com/?q=1', 'example.com', 80],
    'https://a_b.example.com/{x}[1-3]'    => ['https://a_b.example.com/{x}[1-3]', 'a_b.example.com', 443],
    'http://93.184.216.34:8000/p'         => ['http://93.184.216.34:8000/p', '93.184.216.34', 8000],
  );
  for my $url (sort keys %accepted) {
    my $target = Bot::Runtime::WebTools::_parse_fetch_url($url);
    is_deeply([@{ $target || {} }{qw(url host port)}], $accepted{$url}, "accepts $url");
  }
  ok(Bot::Runtime::WebTools::_parse_fetch_url('http://93.184.216.34/')->{literal}, 'a dotted quad is an address, not a name');
  ok(!Bot::Runtime::WebTools::_parse_fetch_url('https://example.com/')->{literal}, 'a name is resolved');

  my @refused = (
    'ftp://example.com/', 'file:///etc/passwd', 'example.com', 'http://', 'http:///path',
    'http://user@example.com/', 'http://user:pw@example.com/', 'http://example.com@127.0.0.1/',
    'http://example.com\\@127.0.0.1/', 'http://127.0.0.1\\.example.com/',
    'http://exa mple.com/', "http://example.com/\tx", "http://example.com/\r\nHost: x", "http://example.com/\x00",
    'http://[::1]/', 'http://[::ffff:127.0.0.1]/', 'http://[fe80::1%25eth0]/',
    'http://2130706433/', 'http://0x7f000001/', 'http://0x7f.1/', 'http://0177.0.0.1/', 'http://127.1/',
    'http://010.0.0.1/', 'http://1.2.3.4.5/', 'http://256.1.1.1/', 'http://example.123/', 'http://example.0x1f/',
    'http://localhost/', 'http://localhost./', 'http://intranet:8080/',
    'http://%6c%6f%63%61%6c%68%6f%73%74/', "http://b\x{FC}cher.example/",
    'http://example..com/', 'http://-example.com/', 'http://example-.com/', 'http://.example.com/',
    'http://example.com:0/', 'http://example.com:65536/', 'http://example.com:/', 'http://example.com:80a/',
    'http://' . ('a' x 64) . '.example.com/', 'http://' . join('.', ('a' x 60) x 5) . '/',
    'https://example.com/' . ('a' x 8192),
  );
  ok(!Bot::Runtime::WebTools::_parse_fetch_url($_), 'refuses ' . JSON::PP->new->ascii->allow_nonref->encode(substr($_, 0, 60)))
    for @refused;
  ok(!Bot::Runtime::WebTools::_parse_fetch_url(undef), 'refuses an undefined URL');
};

subtest 'the resolver child reports addresses and stops at the deadline' => sub {
  is_deeply([Bot::Runtime::WebTools::_resolve_ipv4('localhost', time + 10)], ['127.0.0.1'], 'localhost resolves through the system resolver');
  ok(!eval { Bot::Runtime::WebTools::_resolve_ipv4('localhost', time - 1); 1 }, 'a lookup past the deadline fails');
  like($@, qr/did not finish/, 'and says the lookup did not finish');
};

subtest 'a loopback URL is refused without a connection' => sub {
  my $listener = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp')
    or plan skip_all => "no loopback listener: $!";
  my $port = $listener->sockport;
  is(summarize_url($bot, "http://127.0.0.1:$port/"), $refused, 'address literal is refused');
  is(summarize_url($bot, "http://localhost:$port/"), $refused, 'single-label name is refused');
  is(summarize_url($bot, "http://127.1:$port/"), $refused, 'short address form is refused');
  is(summarize_url($bot, "http://[::1]:$port/"), $refused, 'IPv6 literal is refused');
  ok(!IO::Select->new($listener)->can_read(0.3), 'nothing connected to the listener');
};

# A stand-in curl on PATH. It logs its arguments and answers from a plan keyed
# by the URL it was given, so no test here touches the network.
my $dir = tempdir(CLEANUP => 1);
open my $fh, '>', "$dir/curl" or die $!;
print {$fh} <<'FAKE';
#!/usr/bin/env perl
use strict;
use warnings;
use JSON::PP ();
my %value;
for my $i (0 .. $#ARGV - 1) { $value{$ARGV[$i]} = $ARGV[$i + 1] if $ARGV[$i] eq '-w' || $ARGV[$i] eq '--resolve' }
open my $log, '>>', $ENV{FAKE_CURL_LOG} or die $!;
print {$log} JSON::PP::encode_json(\@ARGV), "\n";
close $log;
open my $in, '<', $ENV{FAKE_CURL_PLAN} or die $!;
my $plan = JSON::PP::decode_json(do { local $/; <$in> });
my $step = $plan->{$ARGV[-1]} or exit 22;
my ($pinned) = ($value{'--resolve'} // '') =~ /\A[^:]+:[0-9]+:([0-9.]+)/;
my %field = (
  content_type => $step->{type} // 'text/plain', http_code => $step->{status} // 200,
  remote_ip => $step->{peer} // $pinned // '', redirect_url => $step->{redirect} // '',
);
(my $write_out = $value{'-w'}) =~ s/%\{(\w+)\}/$field{$1}/g;
print $step->{body} // '', $write_out;
FAKE
close $fh;
chmod 0755, "$dir/curl";
local $ENV{PATH} = "$dir:$ENV{PATH}";
local $ENV{FAKE_CURL_LOG} = "$dir/log";
local $ENV{FAKE_CURL_PLAN} = "$dir/plan";

# Returns summarize_url's text and the argument list of each curl run.
sub fetch {
  my (%args) = @_;
  open my $plan, '>', $ENV{FAKE_CURL_PLAN} or die $!;
  print {$plan} JSON::PP::encode_json($args{plan} || {});
  close $plan;
  open my $log, '>', $ENV{FAKE_CURL_LOG} or die $!;
  close $log;
  no warnings 'redefine';
  local *Bot::Runtime::WebTools::_resolve_ipv4 = sub {
    my $addresses = ($args{dns} || {})->{ $_[0] } or die "lookup failed\n";
    return @$addresses;
  };
  my $out = summarize_url($bot, $args{url});
  open $log, '<', $ENV{FAKE_CURL_LOG} or die $!;
  my @runs = map { JSON::PP::decode_json($_) } <$log>;
  return ($out, @runs);
}

subtest 'a public page is fetched from its checked addresses only' => sub {
  my ($out, @runs) = fetch(
    url  => 'HTTPS://News.Example.test/story?id={1,2}&p=[1-9]#top',
    dns  => { 'news.example.test' => [$public, '8.8.4.4'] },
    plan => { 'https://news.example.test/story?id={1,2}&p=[1-9]' => { body => 'the whole story' } },
  );
  like($out, qr/--- BEGIN PAGE TEXT ---\nthe whole story\n--- END PAGE TEXT ---/, 'page text is returned');
  is(scalar @runs, 1, 'one curl run');
  my @argv = @{ $runs[0] };
  is($argv[0], '-q', 'curl ignores any curlrc');
  is($argv[-1], 'https://news.example.test/story?id={1,2}&p=[1-9]', 'curl gets the rebuilt URL');
  my %flag = map { $_ => 1 } @argv;
  ok($flag{'--globoff'}, 'braces and brackets are not expanded into more requests');
  ok($flag{'-4'}, 'IPv4 only');
  ok(!grep({ /\A(?:-[A-Za-z]*L[A-Za-z]*|--location(?:-trusted)?)\z/ } @argv), 'curl follows no redirect itself');
  my %option = map { $argv[$_] => $argv[$_ + 1] } grep { $argv[$_] =~ /\A--/ } 0 .. $#argv - 1;
  is($option{'--resolve'}, "news.example.test:443:$public,8.8.4.4", 'curl is pinned to the checked addresses');
  is($option{'--noproxy'}, '*', 'no proxy can resolve the name instead');
  is($option{'--proto'}, '=http,https', 'http and https only');
};

subtest 'a name with any non-public address is refused before curl runs' => sub {
  for my $addresses (['192.168.1.20'], ['127.0.0.1'], ['100.100.1.2'], ['169.254.169.254'], [$public, '10.0.0.8']) {
    my ($out, @runs) = fetch(
      url => 'http://wiki.example.test:8888/health', dns => { 'wiki.example.test' => $addresses },
      plan => { 'http://wiki.example.test:8888/health' => { body => 'internal' } },
    );
    is($out, $refused, "refuses a name resolving to @$addresses");
    is(scalar @runs, 0, 'curl never runs');
  }
  my ($out, @runs) = fetch(url => 'http://10.0.0.8/admin', plan => { 'http://10.0.0.8/admin' => { body => 'internal' } });
  is($out, $refused, 'refuses a private address literal');
  is(scalar @runs, 0, 'curl never runs for it');
};

subtest 'every redirect is checked like the first URL' => sub {
  my %first = ('https://short.example.test/abc' => { status => 302, redirect => 'http://target.example.test:8080/page', body => 'moved' });
  my ($out, @runs) = fetch(
    url  => 'https://short.example.test/abc',
    dns  => { 'short.example.test' => [$public], 'target.example.test' => ['8.8.8.8'] },
    plan => { %first, 'http://target.example.test:8080/page' => { body => 'the landing page' } },
  );
  like($out, qr/\nthe landing page\n/, 'a public redirect target is fetched');
  unlike($out, qr/moved/, 'the redirect response body is not the page');
  is(scalar @runs, 2, 'one curl run per hop');
  ok(grep({ $_ eq "target.example.test:8080:8.8.8.8" } @{ $runs[1] }), 'the second hop is pinned to its own checked address');

  for my $inside ('http://192.168.1.1/', 'http://127.0.0.1:11434/api/tags', 'http://localhost/', 'ftp://files.example.test/x',
                  'http://[fd00::1]/', 'http://lan.example.test/') {
    my ($refusal, @hops) = fetch(
      url  => 'https://short.example.test/abc',
      dns  => { 'short.example.test' => [$public], 'lan.example.test' => ['10.1.2.3'] },
      plan => { 'https://short.example.test/abc' => { status => 302, redirect => $inside, body => 'moved' },
                $inside => { body => 'internal', peer => '10.1.2.3' } },
    );
    is($refusal, $refused, "refuses a redirect to $inside");
    is(scalar @hops, 1, 'and never requests it');
  }
};

subtest 'redirects are bounded' => sub {
  my ($out, @runs) = fetch(
    url  => 'https://loop.example.test/',
    dns  => { 'loop.example.test' => [$public] },
    plan => { 'https://loop.example.test/' => { status => 301, redirect => 'https://loop.example.test/', body => 'again' } },
  );
  is($out, 'URL fetch failed right now.', 'a redirect loop is a failed fetch');
  is(scalar @runs, 9, 'after the first request and eight redirects');
};

subtest 'a response from an unchecked address is discarded' => sub {
  my ($out) = fetch(
    url  => 'https://rebind.example.test/',
    dns  => { 'rebind.example.test' => [$public] },
    plan => { 'https://rebind.example.test/' => { body => 'internal page', peer => '192.168.1.20' } },
  );
  is($out, 'URL fetch failed right now.', 'the body is not returned');
};

subtest 'a failed lookup is a failed fetch, not a refusal' => sub {
  my ($out, @runs) = fetch(url => 'https://flaky.example.test/', plan => { 'https://flaky.example.test/' => { body => 'x' } });
  is($out, 'URL fetch failed right now.', 'reported as a failure');
  is(scalar @runs, 0, 'curl never runs');
};

done_testing;
