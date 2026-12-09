use strict;
use warnings;
use Test::More;
use File::Find ();

# Perl reads a raw non-ASCII character in a file without `use utf8` as the
# bytes of its UTF-8 encoding, so a pattern or message spelled with one doesn't
# mean what it shows (#120). The bots' code stays ASCII-only: write such
# characters as \x{...} escapes.
my @files = glob('*.pl');
File::Find::find({ no_chdir => 1, wanted => sub { push @files, $File::Find::name if /\.pm\z/ && -f } }, 'lib');

# Guard against a file search that finds nothing and passes vacuously.
cmp_ok(scalar(grep { /\.pl\z/ } @files), '>=', 4, 'scans the bot scripts');
cmp_ok(scalar(grep { /\.pm\z/ } @files), '>=', 30, 'scans the modules under lib/');
my ($deepest) = sort { $b <=> $a } map { tr{/}{} } grep { /\.pm\z/ } @files;
cmp_ok($deepest // 0, '>=', 4, 'reaches the deepest module directories (lib/Bot/Runtime/RaiderPlugin/)');

my @offenders;
for my $file (sort @files) {
  open my $fh, '<:raw', $file or die "$file: $!";
  while (my $line = <$fh>) {
    push @offenders, "$file:$." if $line =~ /[^\x00-\x7F]/;
  }
  close $fh;
}
is_deeply(\@offenders, [], 'no byte above 0x7F; write such characters as \x{...} escapes')
  or diag("non-ASCII bytes at: @offenders");

done_testing;
