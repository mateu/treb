use strict;
use warnings;
use Test::More;
use Time::Local qw(timegm);
use Burt::Dream::LooseEnds;

my $T0 = timegm(0, 0, 0, 1, 0, 2026);    # 2026-01-01 00:00:00 UTC

sub jline {
    my ($hours, $nick, $text) = @_;
    my @t = gmtime($T0 + $hours * 3600);
    return sprintf '[%04d-%02d-%02d %02d:%02d UTC] <%s> %s',
        $t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $nick, $text;
}

{
    my $ask = 'burt_bot: Which route should I pick?';
    my $request = "Alice: you never provided the options. Drop them and I'll compare.";
    for my $case (
        [$request, 'awaiting_clarification'],
        ['Alice: What are the options?', 'awaiting_clarification'],
        ['Alice: Please paste the details.', 'awaiting_clarification'],
        ['Bob: Please paste the details.', 'unanswered'],
        ['Alice: Take the train. Send me a postcard.', 'closed'],
        [$request, 'closed', 'burt_bot', 'Alice: Take the train.'],
        [$request, 'closed', 'Alice', 'never mind'],
        [$request, 'unanswered', 'Alice', $ask],
    ) {
        my ($reply, $expected, $nick, $text) = @$case;
        my @rows = (jline(0,'Alice',$ask), jline(1,'burt_bot',$reply));
        push @rows, jline(2,$nick,$text) if defined $nick;
        my (undef, $r) = sweep_of(now=>$T0+6*3600, journal=>\@rows);
        is $r->{open} ? $r->{nudges}[0]{state} : 'closed', $expected,
            "$reply -> $expected";
    }
}

sub sweep_of {
    my (%args) = @_;
    my $journal = delete $args{journal} || [];
    my $d = Burt::Dream::LooseEnds->new(%args);
    $d->ingest($journal);
    return ($d, $d->sweep);
}

{
    my ($d, $r) = sweep_of(
        now     => $T0 + 6 * 3600,
        journal => [ jline(0, 'mateu', 'burt_bot: would you like a field trip?') ],
    );
    is $r->{total}, 1, 'one loop staged';
    is $r->{open},  1, 'loop still open';
    is scalar @{ $r->{nudges} }, 1, 'loop is nudgeable';
    like $r->{nudges}[0]{line}, qr/^loose end: mateu asked 6h ago/, 'rendered line names asker and age';
    like $r->{nudges}[0]{line}, qr/field trip/, 'rendered line keeps the question';
    ok $r->{nudges}[0]{line} !~ /burt_bot:/, 'addressee prefix stripped from display';
    is ref $r->{nudges}[0]{evidence}, 'ARRAY', 'evidence is a list';
    like $r->{nudges}[0]{evidence}[0]{ts}, qr/UTC\z/, 'evidence carries the journal timestamp';
    is $r->{nudges}[0]{evidence}[0]{nick}, 'mateu', 'evidence carries the asker';
}

for my $case (
    ['Alice: honestly? nothing - no nose down here.', 0],
    ['ALICE, Frankly? It smells like coffee.', 0],
    ['Alice: honestly?', 1],
    ['Alice: honestly? do you mean the kitchen?', 1],
    ['Alice: which room? I need more detail.', 1],
    ['Bob: honestly? nothing - no nose down here.', 1],
) {
    my (undef, $r) = sweep_of(now => $T0 + 6 * 3600, journal => [
        jline(0, 'Alice', 'burt_bot: what do you smell right now?'),
        jline(1, 'burt_bot', $case->[0]),
    ]);
    is $r->{open}, $case->[1], "reply vs clarification: $case->[0]";
}

{
    my $d = Burt::Dream::LooseEnds->new(now => $T0);
    is $d->ingest('<mateu> burt_bot: do you dream?'), 1, 'untimestamped line parses';
    my $r = $d->sweep;
    is $r->{total}, 0, 'untimestamped line is not staged';
}

{
    my @j = (jline(0, 'simcop2387', 'does anyone here run SIRTX on real hardware?'));
    my (undef, $off) = sweep_of(now => $T0 + 10 * 3600, journal => \@j);
    is $off->{total}, 0, 'ambient question ignored by default';
    my (undef, $on) = sweep_of(now => $T0 + 10 * 3600, ambient => 1, journal => \@j);
    is $on->{total}, 1, 'ambient question staged when ambient is enabled';
    is scalar @{ $on->{nudges} }, 1, 'ambient survivor is nudgeable';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 12 * 3600,
        journal => [
            jline(0, 'mateu',    'burt_bot: what do you smell right now?'),
            jline(1, 'burt_bot', 'mateu: nothing - no nose down here, just the lore of one.'),
        ],
    );
    is $r->{rejected}{answered}, 1, 'reply resolves the loop';
    is $r->{open}, 0, 'answered loop is not open';
    is scalar @{ $r->{nudges} }, 0, 'answered loop is never nudged';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 3 * 3600,
        journal => [
            jline(0, 'phschafft', 'burt_bot: can you check the SIRTX log?'),
            jline(1, 'phschafft', 'never mind, found it'),
        ],
    );
    is $r->{rejected}{withdrawn}, 1, 'withdrawal resolves the loop';
    is $r->{open}, 0, 'withdrawn loop is not open';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 8 * 3600,
        journal => [
            jline(0, 'oalders', 'burt_bot: is the router vlan config still broken?'),
            jline(1, 'oalders', 'the router vlan config was my fault'),
        ],
    );
    is $r->{rejected}{moved_on}, 1, 'follow-up statement resolves the loop';
    is $r->{open}, 0, 'moved-on loop is not open';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 20 * 3600,
        journal => [
            jline(0, 'mateu', 'burt_bot: what about the field trip?'),
            jline(5, 'mateu', 'burt_bot: what about the field trip?'),
        ],
    );
    is $r->{total}, 1, 'repeat ask is deduped';
    is $r->{nudges}[0]{repeat}, 2, 'repeat count kept';
    is scalar @{ $r->{nudges}[0]{evidence} }, 2, 'both mentions keep evidence';
    is int($r->{nudges}[0]{age_hours}), 15, 'age measured from latest mention';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 600 * 3600,
        journal => [ jline(0, 'mateu', 'burt_bot: any news on the tunnel?') ],
    );
    is $r->{rejected}{expired}, 1, 'stale loop expires';
    is $r->{open}, 0, 'expired loop is not open';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 1800,
        journal => [ jline(0, 'mateu', 'burt_bot: status of the tunnel?') ],
    );
    is $r->{open}, 1, 'too-young loop stays open';
    is scalar @{ $r->{nudges} }, 0, 'too-young loop is not nudged';
    is $r->{blocked}[0]{reason}, 'too_young', 'blocked with a reason';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 400 * 3600,
        ambient => 1,
        journal => [ jline(0, 'phschafft', 'does anyone know a good ogham font?') ],
    );
    is $r->{open}, 1, 'old ambient loop still open';
    is scalar @{ $r->{nudges} }, 0, 'old ambient loop is not nudged';
    is $r->{blocked}[0]{reason}, 'low_score', 'blocked for low score';
}

{
    my ($d, $r) = sweep_of(
        now       => $T0 + 102 * 3600,
        max_lines => 2,
        journal   => [
            jline(2,   'a_nick', 'burt_bot: alpha router broken?'),
            jline(30,  'b_nick', 'burt_bot: beta vlan tagged?'),
            jline(100, 'c_nick', 'burt_bot: gamma switch stack?'),
        ],
    );
    is scalar @{ $r->{nudges} }, 2, 'line budget enforced';
    is $r->{nudges}[0]{nick}, 'c_nick', 'freshest direct question ranks first';
    is $r->{nudges}[1]{nick}, 'b_nick', 'older question ranks second';
    is $r->{blocked}[0]{reason}, 'over_line_budget', 'third loop reported as over budget';
    cmp_ok $r->{nudges}[0]{score}, '>', $r->{nudges}[1]{score}, 'scores descend';
}

{
    my @j = (jline(0, 'mateu', 'burt_bot: what about the field trip?'));
    my (undef, $a) = sweep_of(now => $T0 + 5 * 3600, journal => \@j);
    my (undef, $b) = sweep_of(now => $T0 + 5 * 3600, journal => \@j);
    is $a->{nudges}[0]{id}, $b->{nudges}[0]{id}, 'same loop, same id';
    my (undef, $c) = sweep_of(
        now     => $T0 + 5 * 3600,
        journal => [ jline(0, 'phschafft', 'burt_bot: what about the field trip?') ],
    );
    isnt $a->{nudges}[0]{id}, $c->{nudges}[0]{id}, 'different asker, different id';
}

{
    my ($d, $r) = sweep_of(
        now     => $T0 + 6 * 3600,
        journal => [ jline(0, 'mateu', 'burt_bot: would you like a field trip?') ],
    );
    my @out = $d->render($r);
    is scalar @out, 2, 'header plus one nudge';
    like $out[0], qr/^dreaming: 1 open, 0 resolved, 0 expired, 0 over budget$/, 'header counts';
    like $out[1], qr/loose end: mateu/, 'nudge line rendered';
}

{
    my ($d, $r) = sweep_of(
        now     => $T0 + 6 * 3600,
        journal => [ jline(0, 'mateu', 'burt_bot: would you like a field trip?') ],
    );
    my $id = $r->{nudges}[0]{id};
    is $d->note_nudge($id), 1, 'first nudge recorded';
    $d->note_nudge($id);
    is $d->note_nudge($id), 3, 'nudge counter increments';
    my $again = $d->sweep;
    is scalar @{ $again->{nudges} }, 0, 'loop out of nudge budget';
    is $again->{blocked}[0]{reason}, 'nudge_budget', 'budget exhaustion reported';
}

{
    my (undef, $r) = sweep_of(
        now     => $T0 + 6 * 3600,
        journal => [ jline(0, 'mateu', 'burt_bot: are you ok?') ],
    );
    is $r->{total}, 0, 'all-stopword question is dropped';
}

{
    like(Burt::Dream::LooseEnds->concept, qr/debt ledger/, 'concept is self-describing');
    my $d = Burt::Dream::LooseEnds->new(now => $T0);
    is $d->ingest([ '', 'garbage line without a nick' ]), 0, 'unparseable lines ignored';
    is $d->sweep->{total}, 0, 'empty journal sweeps clean';
}

done_testing();
