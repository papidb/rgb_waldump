use strict;
use warnings;

# Select the fields emitted by bwaldump from PostgreSQL 18 pg_waldump.
while (<>) {
    m{^rmgr:\s+(\S+)\s+len \(rec/tot\):\s*\d+/\s*(\d+), tx:\s*(\d+), lsn: ([A-F0-9]+/[A-F0-9]+), prev ([A-F0-9]+/[A-F0-9]+),}
        or die "unexpected pg_waldump line $.";
    my ($rmgr, $len, $xid, $lsn, $prev) = ($1, $2, $3, $4, $5);
    my $row = "lsn=$lsn prev=$prev xid=$xid rmgr=$rmgr len=$len";
    if ($rmgr eq "Heap" && /desc: ((?:INSERT|UPDATE|HOT_UPDATE)(?:\+INIT)?|DELETE)\s/) {
        my $op = $1;
        m{blkref #0: rel (\d+/\d+/\d+) blk (\d+)} or die "missing heap block at $lsn";
        my ($rel, $blk) = ($1, $2);
        $row .= " op=$op rel=$rel blk=$blk";
        if ($op =~ /UPDATE/ && /blkref #1:/) {
            m{blkref #1: rel \Q$rel\E blk (\d+)} or die "unexpected old heap block at $lsn";
            $row .= " old_blk=$1";
        }
    }
    print "$row\n";
}
