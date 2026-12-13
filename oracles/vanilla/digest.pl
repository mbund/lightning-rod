#!/usr/bin/env perl
# digest.pl [--exact] < TRACE: one line per tick, the tick's trace line and an MD5 of the rows under
# it, so a golden is kilobytes and not megabytes. --exact keeps only what must match on every scene
# (counts, block hashes, random, the fuse at each row's end): HotSpot's sin and cos differ from Zig's
# by ulps, so chain scenes compare these, water and fire scenes every bit. To find where two traces
# part, diff them before digesting.
use strict;
use warnings;
use Digest::MD5;
my $exact = @ARGV && $ARGV[0] eq '--exact';
my ($head, $md5);
sub done { print "$head rows=", $md5->hexdigest, "\n" if defined $head }
while (my $line = <STDIN>) {
    if ($line =~ /^trace /) { done(); chomp($head = $line); $md5 = Digest::MD5->new; next }
    next unless defined $head && $line =~ /^ [0-9a-f-]/;
    if ($exact) { my @fields = split ' ', $line; $line = "$fields[-1]\n" }
    $md5->add($line);
}
done();
