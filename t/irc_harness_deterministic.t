use strict;
use warnings;
use Test::More;

# Must match NON_ASCII_PROBE in script/irc_harness.py.
my $non_ascii_probe = "\x{169B}\x{1693}\x{1682}\x{1682}\x{1691}\x{1680}\x{1681}\x{1692}\x{168F}\x{1688}\x{1681}\x{1691}\x{1688}\x{169C} caf\x{E9} \x{1F600}";

my $should_run = ($ENV{RUN_IRC_HARNESS_DETERMINISTIC} // '') ne '' || ($ENV{CI} // '') ne '';

if (!$should_run) {
    plan skip_all => 'set RUN_IRC_HARNESS_DETERMINISTIC=1 to run deterministic IRC harness integration test';
}

my $cmd = 'script/run-local-irc-harness.sh --mode deterministic';
my $output = `$cmd 2>&1`;
my $rc = $? >> 8;

my ($run_dir) = $output =~ /"run_dir"\s*:\s*"([^"]+)"/;
diag("harness run_dir: $run_dir") if $run_dir;

if ($rc != 0) {
    diag("harness command failed: $cmd (exit $rc)");
    diag($output);

    if ($run_dir && -d $run_dir) {
        for my $name (qw(behavior_report.txt evaluation.txt transcript.log burt.log treb.log conversation.log summary.json)) {
            my $path = "$run_dir/$name";
            next unless -e $path;
            my $tail = `tail -n 120 "$path" 2>&1`;
            diag("==== tail $path ====");
            diag($tail);
        }
    }
}

is($rc, 0, 'deterministic IRC harness exits cleanly');

# Exercise the real IRC event wiring, not just the observer helper in isolation.
if ($rc == 0 && $run_dir) {
    open my $bfh, '<', "$run_dir/burt.log" or die "burt.log: $!";
    my @scans = grep { /\[info\] Loose Ends sleep #lab: staged \d+\s*$/ } <$bfh>;
    close $bfh;
    cmp_ok(scalar @scans, '>=', 2, 'real Burt joins and repeatedly scans at idle');

    require DBI;
    for my $bot (qw(burt treb)) {
        my $db="$run_dir/$bot-harness.sqlite";
        ok(-f $db, "$bot harness database exists");
        my $dbh=DBI->connect("dbi:SQLite:dbname=$db",'','',{RaiseError=>1});
        cmp_ok($dbh->selectrow_array("SELECT COUNT(*) FROM public_messages WHERE nick='Alice' AND direction='in'"),'>',0,
            "$bot captures human channel messages in real event path");
        cmp_ok($dbh->selectrow_array("SELECT COUNT(*) FROM public_messages WHERE direction='out'"),'>',0,
            "$bot captures outgoing dispatches");
        is($dbh->selectrow_array("SELECT COUNT(*) FROM public_messages WHERE message='time:' AND nick='Alice'"),1,
            "$bot journals exact utility command before command handler consumes it");
        $dbh->disconnect;

        # The probe arrives as UTF-8 octets; the bot must store decoded characters, not mojibake.
        my $udbh=DBI->connect("dbi:SQLite:dbname=$db",'','',{RaiseError=>1,sqlite_unicode=>1});
        is($udbh->selectrow_array("SELECT COUNT(*) FROM public_messages WHERE nick='Alice' AND direction='in' AND instr(message, ?) > 0",
            undef, $non_ascii_probe), 1, "$bot stores Alice's non-ASCII probe as the characters she sent");
        $udbh->disconnect;
    }

    open my $tfh, '<:encoding(UTF-8)', "$run_dir/transcript.log" or die "transcript.log: $!";
    my $transcript = do { local $/; <$tfh> };
    like($transcript, qr/FAKE-OLLAMA saw non-ASCII probe intact/, 'model input carries the non-ASCII probe intact');
    unlike($transcript, qr/FAKE-OLLAMA saw non-ASCII probe as mojibake/, 'model input never carries the probe as mojibake');
}

done_testing;
