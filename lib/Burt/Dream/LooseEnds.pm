package Burt::Dream::LooseEnds;

use strict;
use warnings;
# Adapted from burt-agent's Loose Ends sketch, revision df5f2046:
# https://gist.github.com/burt-agent/1bb59322ec2545702df832127585ebe3
use Bot::IRCIdentity qw(irc_fold);
use Encode qw(encode_utf8);
use Digest::SHA qw(sha1_hex);
use Time::Local qw(timegm);

our $VERSION = '0.01';

my %STOP = map { $_ => 1 } qw(
    a about after all also am an and any are as at back be been before but by can
    could did do does doing done for from get got had has have he her here him his
    how i if in into is it its just like me mind more my no not now of okay ok on
    once one only or other our out over said say says she should so some still than
    that the their them then there these they thing think this to too up us very was
    we well were what when where which who why will with would yes you your yours
    hey hi hello yo burt_bot
);

my $WITHDRAW = qr/\b(?:never\s?mind|nevermind|don'?t\s+worry|scratch\s+that|ignore\s+that|forget\s+it|no\s+worries)\b/i;

sub concept {
    return join ' ',
        'Loose Ends sleep: the light phase collects unanswered questions with',
        'their source lines; the REM phase tries to falsify each one against',
        'the same journal; the deep phase nudges at most a few survivors.',
        'Nothing promotes into long-term memory - the output is a debt',
        'ledger, not a diary.';
}

sub new {
    my ($class, %args) = @_;
    my $self = bless {
        me              => lc($args{me} // 'burt_bot'),
        half_life_hours => $args{half_life_hours} // 168,
        expire_hours    => $args{expire_hours}    // 504,
        min_age_hours   => $args{min_age_hours}   // 1,
        min_score       => $args{min_score}       // 0.25,
        max_nudges      => $args{max_nudges}      // 3,
        max_lines       => $args{max_lines}       // 4,
        ambient         => $args{ambient} ? 1 : 0,
        now             => $args{now},
        lines           => [],
        nudged          => {},
    }, $class;
    return $self;
}

sub ingest {
    my ($self, $input) = @_;
    return 0 unless defined $input;
    my @raw = ref $input eq 'ARRAY' ? @$input : split /\n/, $input;
    my $added = 0;
    for my $chunk (@raw) {
        my $rec = $self->_parse($chunk) or next;
        push @{ $self->{lines} }, $rec;
        $added++;
    }
    return $added;
}

# The live journal already has structured rows. Never parse a message as
# another timestamp or speaker, even when it contains a pasted transcript.
sub ingest_row {
    my ($self, $row) = @_;
    my $text = $row->{message};
    $text =~ s/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/ /g;
    my $out = $row->{direction} eq 'out';
    return if $out && $text =~ /\ALoose ends:/i;
    push @{ $self->{lines} }, {
        n => $row->{id}, ts => $row->{utc}, epoch => $row->{received_at},
        nick => $out ? $self->{me} : $row->{nick}, text => $text,
    };
}

sub note_nudge {
    my ($self, $id) = @_;
    return 0 unless defined $id && length $id;
    $self->{nudged}{$id}++;
    return $self->{nudged}{$id};
}

sub sweep {
    my ($self, %args) = @_;
    my $now = $args{now} // $self->{now};
    $now //= @{ $self->{lines} } ? $self->{lines}[-1]{epoch} : time();
    $now //= time();

    my @loops = $self->_phase_light;
    $self->_phase_rem(\@loops);
    my ($open, $blocked, $nudges, $rejected) = $self->_phase_deep(\@loops, $now);

    return {
        phases   => [qw(light rem deep)],
        total    => scalar @loops,
        open     => scalar @$open,
        rejected => $rejected,
        nudges   => $nudges,
        blocked  => $blocked,
    };
}

sub render {
    my ($self, $digest) = @_;
    my $r    = $digest->{rejected} || {};
    my $done = ($r->{answered} || 0) + ($r->{moved_on} || 0) + ($r->{withdrawn} || 0);
    my @over = grep { $_->{reason} eq 'over_line_budget' } @{ $digest->{blocked} || [] };
    my @out  = sprintf(
        'dreaming: %d open, %d resolved, %d expired, %d over budget',
        $digest->{open}, $done, $r->{expired} || 0, scalar @over,
    );
    push @out, $_->{line} for @{ $digest->{nudges} || [] };
    return @out;
}

sub _phase_light {
    my ($self) = @_;
    my @lines  = @{ $self->{lines} };
    my (@loops, %by_id);

    for my $i (0 .. $#lines) {
        my $l = $lines[$i];
        next unless defined $l->{epoch};
        next if $l->{nick} eq $self->{me};
        next unless $self->_is_question($l->{text});
        my $direct = $self->_to_me($l->{text}) ? 1 : 0;
        next unless $direct || $self->{ambient};
        my $words = $l->{words} //= $self->_content($l->{text});
        next unless @$words;

        my $id = $self->_loop_id($l->{nick}, $words);
        if (my $known = $by_id{$id}) {
            $known->{repeat}++;
            $known->{text} = $self->_clean($l->{text});
            $known->{nick} = $l->{nick};
            $known->{epoch} = $l->{epoch} if $l->{epoch} > $known->{epoch};
            push @{ $known->{sources} }, $i;
            next;
        }

        my $loop = {
            id      => $id,
            nick    => $l->{nick},
            text    => $self->_clean($l->{text}),
            words   => $words,
            epoch   => $l->{epoch},
            direct  => $direct,
            repeat  => 1,
            sources => [$i],
            nudges  => $self->{nudged}{$id} || 0,
        };
        push @loops, $loop;
        $by_id{$id} = $loop;
    }
    return @loops;
}

sub _phase_rem {
    my ($self, $loops) = @_;
    my @lines = @{ $self->{lines} };

    for my $loop (@$loops) {
        my $start = $loop->{sources}[-1] + 1;
        for my $i ($start .. $#lines) {
            my $l     = $lines[$i];
            next unless defined $l->{epoch};
            my $text  = $l->{text};
            my $words = $l->{words} //= $self->_content($text);
            my $asker = irc_fold($l->{nick}) eq irc_fold($loop->{nick});

            if ($asker
                && !$self->_is_question($text)
                && $text =~ $WITHDRAW) {
                $loop->{resolution}  = 'withdrawn';
                $loop->{resolved_by} = $i;
                last;
            }

            # Mark only the adjacent response, then keep looking for closure.
            if ($i == $start && $l->{nick} eq $self->{me}
                && $self->_requests_input($text, $loop->{nick})) {
                $loop->{awaiting_input} = 1;
                next;
            }

            my $need = @{ $loop->{words} } >= 2 ? 2 : 1;
            if ($l->{nick} eq $self->{me}
                && (!$self->_is_question($text)
                    || ($i == $start && $self->_rhetorical_reply($text, $loop->{nick})))
                && ($self->_addresses($text, $loop->{nick})
                    || _overlap($words, $loop->{words}) >= $need)) {
                $loop->{resolution}  = 'answered';
                $loop->{resolved_by} = $i;
                last;
            }

            if ($asker
                && !$self->_is_question($text)
                && _overlap($words, $loop->{words}) >= 2) {
                $loop->{resolution}  = 'moved_on';
                $loop->{resolved_by} = $i;
                last;
            }
        }
    }
    return;
}

sub _phase_deep {
    my ($self, $loops, $now) = @_;
    my @lines = @{ $self->{lines} };
    my (%rejected, @open);

    for my $loop (@$loops) {
        if ($loop->{resolution}) {
            $rejected{ $loop->{resolution} }++;
            next;
        }
        my $age = ($now - $loop->{epoch}) / 3600;
        $age = 0 if $age < 0;
        if ($age > $self->{expire_hours}) {
            $rejected{expired}++;
            next;
        }

        my $hits = 0;
        for my $i ($loop->{sources}[-1] + 1 .. $#lines) {
            my $l = $lines[$i];
            next unless defined $l->{epoch};
            next if $l->{nick} eq $self->{me};
            my $words = $l->{words} //= $self->_content($l->{text});
            $hits++ if _overlap($words, $loop->{words}) >= 2;
            last if $hits == 3;
        }

        my $decay = 0.5 ** ($age / $self->{half_life_hours});
        my $score = (($loop->{direct} ? 1 : 0.4) + 0.15 * $hits) * $decay;

        my $reason;
        if    ($age < $self->{min_age_hours})          { $reason = 'too_young' }
        elsif ($score < $self->{min_score})            { $reason = 'low_score' }
        elsif ($loop->{nudges} >= $self->{max_nudges}) { $reason = 'nudge_budget' }

        $loop->{age_hours} = $age;
        $loop->{score}     = $score;
        $loop->{reason}    = $reason;
        push @open, $loop;
    }

    my @sorted = sort { $b->{score} <=> $a->{score} || $a->{epoch} <=> $b->{epoch} } @open;
    my (@nudges, @blocked);

    for my $loop (@sorted) {
        if (!$loop->{reason} && @nudges < $self->{max_lines}) {
            push @nudges, {
                id        => $loop->{id},
                nick      => $loop->{nick},
                text      => $loop->{text},
                score     => sprintf('%.3f', $loop->{score}),
                age_hours => sprintf('%.1f', $loop->{age_hours}),
                repeat    => $loop->{repeat},
                state     => $loop->{awaiting_input} ? 'awaiting_clarification' : 'unanswered',
                line      => sprintf('loose end: %s asked %dh ago - %s',
                                     $loop->{nick}, int($loop->{age_hours}), _short($loop->{text})),
                evidence  => [
                    map {
                        { n => $lines[$_]{n}, ts => $lines[$_]{ts}, nick => $lines[$_]{nick} }
                    } @{ $loop->{sources} }
                ],
            };
            next;
        }
        push @blocked, { id => $loop->{id}, reason => $loop->{reason} || 'over_line_budget' };
    }

    return (\@open, \@blocked, \@nudges, \%rejected);
}

sub _parse {
    my ($self, $raw) = @_;
    return undef unless defined $raw;
    $raw =~ s/\s+\z//;
    $raw =~ s/\A\s+//;
    return undef if $raw eq '';

    my $rec  = { raw => $raw, n => scalar(@{ $self->{lines} }) + 1 };
    my $rest = $raw;
    if ($rest =~ /\A\[(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d)(?::(\d\d))? UTC\]\s*(.*)\z/s) {
        my ($y, $mo, $d, $h, $mi, $sec, $tail) = ($1, $2, $3, $4, $5, $6, $7);
        $rec->{epoch} = eval { timegm($sec || 0, $mi, $h, $d, $mo - 1, $y) };
        $rec->{ts}    = sprintf('%04d-%02d-%02d %02d:%02d UTC', $y, $mo, $d, $h, $mi);
        $rest = $tail;
    }
    return undef unless $rest =~ /\A<([^>]+)>\s?(.*)\z/s;
    $rec->{nick} = $1;
    $rec->{text} = $2;
    $rec->{epoch} = undef unless defined $rec->{epoch};
    return $rec;
}

sub _content {
    my ($self, $text) = @_;
    return [] unless defined $text;
    my $t  = lc $text;
    my $me = $self->{me};
    $t =~ s/\A\s*\Q$me\E\s*:\s*//;
    $t =~ s/[^a-z0-9_]+/ /g;
    my %seen;
    for my $w (split ' ', $t) {
        next if $w eq '';
        next if length($w) < 3;
        next if $STOP{$w};
        $seen{$w} = 1;
    }
    return [ sort keys %seen ];
}

sub _requests_input {
    my ($self, $text, $nick) = @_;
    return 0 unless $text =~ s/\A\s*\Q$nick\E\s*[:,]\s*//i;
    return 1 if $text =~ /\A(?:what|which|where|when|how|can you|could you|would you)\b.*\?/i;

    # A missing-information preamble can precede the actual request.
    $text =~ s/\A[^.!?]{0,160}\byou\s+(?:never|haven't|didn't)\s+(?:actually\s+)?(?:said|sent|provided|shared|given|mentioned|told|say|send|provide|share|give|mention|tell)\b[^.!?]{0,100}[.!]\s*//i;
    return 1 if $text =~ /\A(?:please\s+)?(?:paste|send|share|show|give|drop)\s+(?:me\s+)?(?:it|them|those|both|that)\s+and\s+I(?:'ll| can| will)\b/i;
    return $text =~ /\A(?:please\s+)?(?:paste|send|share|show|give)\s+(?:me\s+)?(?:the |your )?(?:details|options|examples?|logs?|errors?|output|context|code|names?|versions?|links?|traceback)\b[.!]?\s*\z/i;
}

# Evidence of a reply, not a judgment that it was satisfactory. Only
# relax the question veto for a direct opener followed by a statement.
sub _rhetorical_reply {
    my ($self, $text, $nick) = @_;
    return 0 unless $text =~ /\A\s*\Q$nick\E\s*[:,]\s*(?:honestly|frankly)\?\s+(.+)/i;
    my $rest = $1;
    return $rest =~ /\p{L}/ && !$self->_is_question($rest);
}

sub _is_question {
    my ($self, $text) = @_;
    return 0 unless defined $text;
    return 1 if $text =~ /\?/;
    return 1 if $text =~ /\b(?:can|could|would|will|do|did|are|is|have|has)\s+(?:you|anyone|anybody|someone|somebody)\b/i;
    return 1 if $text =~ /\b(?:what|how|why|when|where|which)\s+(?:about|if)\b/i;
    return 0;
}

sub _to_me {
    my ($self, $text) = @_;
    return 0 unless defined $text;
    my ($me, $t) = ($self->{me}, lc $text);
    return 1 if $t =~ /\A\s*\Q$me\E\s*:/;
    return 1 if $t =~ /\b\Q$me\E\s*[:,]/;
    return 1 if $t =~ /\b(?:hey|hi|yo|thanks)\s+\Q$me\E\b/;
    return 0;
}

sub _addresses {
    my ($self, $text, $nick) = @_;
    return 0 unless defined $text && defined $nick;
    return $text =~ /\A\s*\Q$nick\E\s*[:,]/i ? 1 : 0;
}

sub _loop_id {
    my ($self, $nick, $words) = @_;
    my $key = join '|', irc_fold($nick), sort @$words;
    return substr sha1_hex(encode_utf8($key)), 0, 10;
}

sub _clean {
    my ($self, $text) = @_;
    my $t = $text // '';
    $t =~ s/\A\s*\Q$self->{me}\E\s*[:,]\s*//i;
    $t =~ s/\s+/ /g;
    $t =~ s/\A\s+//;
    return $t;
}

sub _overlap {
    my ($a, $b) = @_;
    return 0 unless ref $a eq 'ARRAY' && ref $b eq 'ARRAY';
    my %in = map { $_ => 1 } @$b;
    my $n  = 0;
    $n++ for grep { $in{$_} } @$a;
    return $n;
}

sub _short {
    my ($text, $max) = @_;
    $max //= 80;
    return '' unless defined $text;
    return $text if length($text) <= $max;
    return substr($text, 0, $max - 3) . '...';
}

1;
