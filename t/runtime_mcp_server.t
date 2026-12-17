use strict;
use warnings;
use Test::More;

use lib 't/lib', 'lib';
use Bot::Runtime::MCPServer qw(build_mcp_server);

{
    package TestRuntimeMemory;

    sub new { bless { notes => {} }, shift }
    sub recall { my ($self, $q) = @_; return "history:$q" }
    sub save_note {
        my ($self, $nick, $content) = @_;
        push @{ $self->{notes}{$nick} ||= [] }, $content;
        return 1;
    }
    sub recall_notes {
        my ($self, $nick, $query) = @_;
        my @rows;
        if (defined $nick && length $nick) {
            @rows = @{ $self->{notes}{$nick} || [] };
        }
        else {
            @rows = map { @$_ } values %{ $self->{notes} };
        }
        if (defined $query && length $query) {
            @rows = grep { index($_, $query) >= 0 } @rows;
        }
        return @rows ? join(' | ', @rows) : '';
    }
    sub update_note { return $_[1] == 7 ? 1 : 0 }
    sub delete_note { return $_[1] == 8 ? 1 : 0 }
}

{
    package TestRuntimeIRC;

    sub new { bless { events => [] }, shift }
    sub yield {
        my ($self, @args) = @_;
        push @{ $self->{events} }, \@args;
        return 1;
    }
}

{
    package TestRuntimeTool;

    sub new { bless {}, shift }
    sub text_result { return $_[1] }
}

{
    package TestRuntimeBot;

    sub new {
        my ($class, %args) = @_;
        my $self = bless {
            memory   => TestRuntimeMemory->new,
            irc      => TestRuntimeIRC->new,
            infos    => [],
            pms      => [],
            cpan     => [],
            urls     => [],
            searches => [],
            slug     => $args{slug},
        }, $class;
        return $self;
    }

    sub _bot_name_slug { return $_[0]->{slug} }
    sub _default_channel { return '#test' }
    sub _mcp_tool_logging_enabled { return 1 }
    sub _cpan_lookup {
        my ($self, $mode, $name) = @_;
        push @{ $self->{cpan} }, [$mode, $name];
        return "cpan:$mode:$name";
    }
    sub _summarize_url {
        my ($self, $url) = @_;
        push @{ $self->{urls} }, $url;
        return "summary:$url";
    }
    sub _search_web {
        my ($self, $query, $limit) = @_;
        push @{ $self->{searches} }, [$query, $limit];
        return "search:$query:$limit";
    }
    sub _current_local_time_text { return '2026-04-03 09:10 MDT' }
    sub _time_text_for_zone {
        my ($self, $zone) = @_;
        return "zone:$zone";
    }
    sub memory { return $_[0]->{memory} }
    sub irc { return $_[0]->{irc} }
    sub info {
        my ($self, $line) = @_;
        push @{ $self->{infos} }, $line;
        return 1;
    }
    sub privmsg {
        my ($self, $nick, $msg) = @_;
        push @{ $self->{pms} }, [$nick, $msg];
        return 1;
    }
}

local $ENV{TREB_FUSEKI_ENABLED} = '1';
my $bot = TestRuntimeBot->new(slug => 'treb');
my $tool = TestRuntimeTool->new;
my $server = build_mcp_server(self => $bot, server_name => 'unit-tools');
ok($server, 'server built');
is($server->{name}, 'unit-tools', 'server name set from argument');

my %tools = map { ($_->{name} => $_) } @{ $server->{tools} || [] };
for my $name (qw(
    stay_silent set_alarm list_alarms cancel_alarm cpan_module summarize_url search_web fuseki_sparql_query current_time time_in
    unicode_lookup recall_history save_note recall_notes update_note delete_note send_private_message whois
)) {
    ok($tools{$name}, "$name tool registered");
}

# The reply cleanup's own list of tool names must stay real tools.
require Bot::Runtime::OutputPipeline;
ok($tools{$_}, "$_ in OutputPipeline's tool names is a registered tool")
  for @Bot::Runtime::OutputPipeline::ECHOED_TOOL_NAMES;

is($tools{stay_silent}{code}->($tool, { reason => 'n/a' }), '__SILENT__', 'stay_silent emits sentinel');

is($tools{cpan_module}{code}->($tool, { name => '  Moo  ' }), 'cpan:module:Moo', 'cpan_module delegates trimmed name');
is_deeply($bot->{cpan}[0], ['module', 'Moo'], 'cpan lookup called with mode and module');
is($tools{cpan_module}{code}->($tool, { name => '   ' }), 'Module name is required.', 'cpan_module rejects empty names');

is($tools{summarize_url}{code}->($tool, { url => '  https://example.com  ' }), 'summary:https://example.com', 'summarize_url delegates trimmed URL');
is_deeply($bot->{urls}, ['https://example.com'], 'summary delegate captured URL');
is($tools{summarize_url}{code}->($tool, { url => '   ' }), 'URL is empty.', 'summarize_url rejects empty URL');
{
    my $before = scalar @{ $bot->{infos} || [] };
    $tools{summarize_url}{code}->($tool, { url => 'https://example.com/long', offset => 12000 });
    $tools{summarize_url}{code}->($tool, { url => 'https://example.com/long' });
    my @logged = @{ $bot->{infos} || [] }[$before .. $#{ $bot->{infos} || [] }];
    is_deeply([grep { /summarize_url/ } @logged],
      ['MCP summarize_url called => https://example.com/long (offset 12000)',
       'MCP summarize_url called => https://example.com/long'],
      'summarize_url logs a continuation offset, and nothing extra for the first page');
}

is($tools{search_web}{code}->($tool, { query => '  perl mcp  ' }), 'search:perl mcp:2', 'search_web delegates trimmed query with default limit');
is_deeply($bot->{searches}[0], ['perl mcp', 2], 'search_web delegate captured defaulted search');
is($tools{search_web}{code}->($tool, { query => '  perl mcp  ', limit => 99 }), 'search:perl mcp:5', 'search_web clamps high limits');
is_deeply($bot->{searches}[1], ['perl mcp', 5], 'search_web delegate captured clamped search');
is($tools{search_web}{code}->($tool, { query => '   ' }), 'Search query is empty.', 'search_web rejects empty query');
like($tools{search_web}{description}, qr/defaults to 2/i, 'search_web description documents default limit');
like($tools{search_web}{description}, qr/Do NOT use this for structured venue-database questions/i, 'search_web description warns against Fuseki crossover');
like($tools{search_web}{description}, qr/prefer `fuseki_sparql_query`/i, 'search_web description points venue facts to Fuseki');

like($tools{fuseki_sparql_query}{description}, qr/Do not invent or guess type IDs/, 'fuseki tool description warns against guessing type ids');
like($tools{fuseki_sparql_query}{description}, qr/do at most one broader follow-up query/i, 'fuseki tool description limits iterative retries');
like($tools{fuseki_sparql_query}{description}, qr/could not verify a reliable match/i, 'fuseki tool description instructs uncertainty for weak castle results');
like($tools{fuseki_sparql_query}{description}, qr/named graphs like `urn:wgraph:/, 'fuseki tool description mentions named graphs');
like($tools{fuseki_sparql_query}{description}, qr/default graph may be empty/i, 'fuseki tool description warns that default graph may be empty');
like($tools{fuseki_sparql_query}{description}, qr/architect statuses are mutually exclusive/i, 'fuseki tool description forbids contradictory architect statuses');
like($tools{fuseki_sparql_query}{description}, qr/Only use the "architect data exists but no human-readable architect label is available" wording when at least one raw `\?architect` binding is present/i, 'fuseki tool description ties unlabeled-architect wording to real architect bindings');

{
    require HTTP::Tiny;
    no warnings 'redefine';
    my @posts;
    local *HTTP::Tiny::new = sub {
        return bless {}, 'TestFusekiHTTP';
    };
    local *TestFusekiHTTP::post = sub {
        my ($self, $url, $args) = @_;
        push @posts, [$url, $args->{content}];
        return {
            success => 1,
            status  => 200,
            reason  => 'OK',
            content => '{"results":{"bindings":[]}}',
        };
    };

    my $json = $tools{fuseki_sparql_query}{code}->($tool, {
        query => 'SELECT ?venue WHERE { ?venue wdt:P31 wd:Q33506 . } LIMIT 5',
    });
    is($json, '[]', 'fuseki tool returns JSON bindings array on success');
    is($posts[0][0], 'http://127.0.0.1:3030/wikidata_venues/sparql', 'fuseki tool uses a local wikidata_venues endpoint by default');
    like($posts[0][1], qr/GRAPH \?graph \s*\{\s*\?venue wdt:P31 wd:Q33506 \.\s*\}/s, 'fuseki tool wraps plain queries in GRAPH ?graph');

    @posts = ();
    $tools{fuseki_sparql_query}{code}->($tool, {
        query => 'SELECT ?venue WHERE { GRAPH <urn:wgraph:spain> { ?venue wdt:P31 wd:Q33506 . } } LIMIT 5',
    });
    unlike($posts[0][1], qr/GRAPH \?graph \{ .* GRAPH <urn:wgraph:spain>/s, 'fuseki tool does not double-wrap explicit GRAPH queries');

    @posts = ();
    {
        local $ENV{TREB_FUSEKI_DEBUG};
        delete $ENV{TREB_FUSEKI_DEBUG};
        my $stderr = '';
        {
            local *STDERR;
            open(STDERR, '>', \$stderr) or die "cannot redirect STDERR: $!";
            $tools{fuseki_sparql_query}{code}->($tool, {
                query => 'SELECT ?venue WHERE { ?venue wdt:P31 wd:Q33506 . } LIMIT 5',
            });
        }
        is($stderr, '', 'fuseki tool writes nothing to STDERR when TREB_FUSEKI_DEBUG is unset');
    }

    {
        local $ENV{TREB_FUSEKI_DEBUG} = '1';
        my $stderr = '';
        {
            local *STDERR;
            open(STDERR, '>', \$stderr) or die "cannot redirect STDERR: $!";
            $tools{fuseki_sparql_query}{code}->($tool, {
                query => 'SELECT ?venue WHERE { ?venue wdt:P31 wd:Q33506 . } LIMIT 5',
            });
        }
        like($stderr, qr/SPARQL QUERY/, 'fuseki tool logs the query dump when TREB_FUSEKI_DEBUG is set');
        like($stderr, qr/FUSEKI RESPONSE/, 'fuseki tool logs the response dump when TREB_FUSEKI_DEBUG is set');
        unlike($stderr, qr/KIMI/i, 'fuseki tool debug output no longer labels the query as KIMI-written');
    }
}

like($tools{current_time}{code}->($tool, {}), qr/^Current local time:/, 'current_time returns formatted line');
like($tools{time_in}{code}->($tool, { zone => '  Europe/London  ' }), qr/Europe\/London/, 'time_in trims zone');
is($tools{time_in}{code}->($tool, { zone => '   ' }), 'Timezone is required.', 'time_in rejects empty zone');

is($tools{recall_history}{code}->($tool, { query => 'deploy' }), 'history:deploy', 'recall_history delegates to memory');
is($tools{recall_history}{code}->($tool, { query => '   ' }), 'History query is required.', 'recall_history rejects empty query');
is($tools{save_note}{code}->($tool, { nick => '  alice  ', content => '  likes perl  ' }), 'Note saved about alice.', 'save_note trims nick and content');
is($tools{save_note}{code}->($tool, { nick => '  ', content => 'likes perl' }), 'Nick is required.', 'save_note requires nick');
is($tools{save_note}{code}->($tool, { nick => 'alice', content => '   ' }), 'Note content is required.', 'save_note requires content');
like($tools{recall_notes}{code}->($tool, { nick => 'alice' }), qr/likes perl/, 'recall_notes returns note content');
is($tools{update_note}{code}->($tool, { id => 7, content => 'updated' }), 'Note #7 updated.', 'update_note success path');
is($tools{update_note}{code}->($tool, { id => 0, content => 'updated' }), 'Note id must be a positive integer.', 'update_note validates id');
is($tools{update_note}{code}->($tool, { id => 7, content => '   ' }), 'Note content is required.', 'update_note validates content');
is($tools{delete_note}{code}->($tool, { id => 8 }), 'Note #8 deleted.', 'delete_note success path');
is($tools{delete_note}{code}->($tool, { id => 'bogus' }), 'Note id must be a positive integer.', 'delete_note validates id');

is($tools{send_private_message}{code}->($tool, { nick => '  alice  ', message => '  hello  ', reason => '  requested by bob  ' }), 'Private message sent to alice.', 'send_private_message trims fields');
is(scalar @{ $bot->{pms} }, 2, 'send_private_message sends message and reason');
is_deeply($bot->{pms}[0], ['alice', 'hello'], 'primary PM sent');
is_deeply($bot->{pms}[1], ['alice', '(reason: requested by bob)'], 'reason PM sent to trimmed nick');
is($tools{send_private_message}{code}->($tool, { nick => ' ', message => 'hello' }), 'Nick is required.', 'send_private_message requires nick');
is($tools{send_private_message}{code}->($tool, { nick => 'alice', message => '   ' }), 'Message is required.', 'send_private_message requires message');

like($tools{whois}{code}->($tool, { nick => '  alice  ' }), qr/WHOIS request sent/, 'whois trims nick and acknowledges request');
is_deeply($bot->{irc}{events}[0], ['whois', 'alice'], 'whois delegated to IRC client');
is($tools{whois}{code}->($tool, { nick => '   ' }), 'Nick is required.', 'whois requires nick');

for my $case (
    { slug => 'burt',   env => undef, expect => 0 },
    { slug => 'burt',   env => '1',   expect => 0 },
    { slug => 'critic', env => '1',   expect => 0 },
    { slug => 'astrid', env => '1',   expect => 0 },
    { slug => 'treb',   env => undef, expect => 0 },
    { slug => 'treb',   env => '0',   expect => 0 },
    { slug => 'treb',   env => '1',   expect => 1 },
) {
    local $ENV{TREB_FUSEKI_ENABLED};
    if (defined $case->{env}) {
        $ENV{TREB_FUSEKI_ENABLED} = $case->{env};
    }
    else {
        delete $ENV{TREB_FUSEKI_ENABLED};
    }
    my $other_bot = TestRuntimeBot->new(slug => $case->{slug});
    my $other_server = build_mcp_server(self => $other_bot, server_name => 'matrix-tools');
    my %other_tools = map { ($_->{name} => $_) } @{ $other_server->{tools} || [] };
    my $label = "slug=$case->{slug} env=" . ($case->{env} // 'unset');
    if ($case->{expect}) {
        ok($other_tools{fuseki_sparql_query}, "fuseki_sparql_query registered for $label");
    }
    else {
        ok(!$other_tools{fuseki_sparql_query}, "fuseki_sparql_query not registered for $label");
        unlike($other_tools{search_web}{description}, qr/fuseki/i, "search_web description omits fuseki for $label");
        unlike($other_tools{search_web}{description}, qr/venue/i, "search_web description omits venue for $label");
    }
}

# #118: a reply's mojibake repair log names the tools of its turn, so every
# registered tool records its name when called (do_raid starts each list).
subtest '118/AC-8: every tool call records its name for the turn' => sub {
    $bot->{_turn_tool_names} = [];
    is($tools{stay_silent}{code}->($tool, { reason => 'n/a' }), '__SILENT__', 'the result is unchanged');
    is($tools{recall_history}{code}->($tool, { query => 'deploy' }), 'history:deploy', 'a second tool, also unchanged');
    like($tools{list_alarms}{code}->($tool, 'not a hash'), qr/\AError: Invalid arguments/, 'a reminder tool from its own module');
    is_deeply($bot->{_turn_tool_names}, [qw(stay_silent recall_history list_alarms)], 'names recorded in call order');
};

# #120: the accented examples were raw bytes, so the model read them garbled.
subtest '120/AC-5: the Fuseki description shows real accented letters' => sub {
    my $description = $tools{fuseki_sparql_query}{description} // '';
    like($description, qr/Castle\/Ch\x{E2}teau\//, 'Chateau with U+00E2');
    like($description, qr/`ch\x{E2}teau` vs `chateau`/, 'chateau with U+00E2 beside its plain spelling');
    like($description, qr/`Pastr\x{E9}` vs `Pastre`/, 'Pastre with U+00E9');
    like($description, qr/`Ast\x{E9}rix` vs `Asterix`/, 'Asterix with U+00E9');
    unlike($description, qr/\x{C3}/, 'no garbled U+00C3');
};

done_testing;
