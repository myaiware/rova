#!/bin/bash
# Zero-copy audit: scans src/core, src/db, src/render for banned tokens after stripping comments and literals.
# Usage: scripts/audit_zerocopy.sh [repo_root]
# Suppress one token on one line with a trailing comment: audit:allow(<token>) <reason>

set -u

script_dir=$(cd "$(dirname "$0")" && pwd)
root=${1:-$(dirname "$script_dir")}

for dir in src/core src/db src/render; do
    if [ ! -d "$root/$dir" ]; then
        echo "audit_zerocopy: missing directory $root/$dir" >&2
        exit 2
    fi
done

exec /usr/bin/perl -e '
use strict;
use warnings;
use File::Find;

my $root = shift @ARGV;
my @dirs = map { "$root/$_" } qw(src/core src/db src/render);

my @files;
find({ no_chdir => 1, wanted => sub {
    push @files, $File::Find::name if -f $_ && $_ =~ /\.(?:c|h|cc|cpp|hpp|m|mm)\z/;
} }, @dirs);
@files = sort @files;

my @rules = (
    ["std::string",          qr/\bstd::string\b/],
    ["std::shared_ptr",      qr/\bstd::shared_ptr\b/],
    ["std::unique_ptr",      qr/\bstd::unique_ptr\b/],
    ["std::make_shared",     qr/\bstd::make_shared\b/],
    ["std::make_unique",     qr/\bstd::make_unique\b/],
    ["std::map",             qr/\bstd::map\b/],
    ["std::multimap",        qr/\bstd::multimap\b/],
    ["std::unordered_map",   qr/\bstd::unordered_map\b/],
    ["std::unordered_multimap", qr/\bstd::unordered_multimap\b/],
    ["std::vector",          qr/\bstd::vector\b/],
    ["std::list",            qr/\bstd::list\b/],
    ["std::deque",           qr/\bstd::deque\b/],
    ["std::function",        qr/\bstd::function\b/],
    ["NSString",             qr/\bNSString\b/],
    ["NSMutableString",      qr/\bNSMutableString\b/],
    ["NSNumber",             qr/\bNSNumber\b/],
    ["NSArray",              qr/\bNSArray\b/],
    ["NSMutableArray",       qr/\bNSMutableArray\b/],
    ["NSDictionary",         qr/\bNSDictionary\b/],
    ["NSMutableDictionary",  qr/\bNSMutableDictionary\b/],
    ["NSTableView",          qr/\bNSTableView\b/],
    ["NSCollectionView",     qr/\bNSCollectionView\b/],
    ["NSView",               qr/\bNSView\b/],
    ["malloc(",              qr/\bmalloc\s*\(/],
    ["calloc(",              qr/\bcalloc\s*\(/],
    ["realloc(",             qr/\brealloc\s*\(/],
    ["strdup(",              qr/\bstrdup\s*\(/],
    ["new",                  qr/(?<![\w])new(?![\w])/],
    ["delete",               qr/(?<![\w])delete(?![\w])/],
    ["newBufferWithBytes:",  qr/\bnewBufferWithBytes\s*:/],
    ["newBufferWithLength:", qr/\bnewBufferWithLength\s*:/],
    ["replaceRegion:",       qr/\breplaceRegion\s*:/],
);

sub blank {
    my ($s, $keep) = @_;
    my $nl = ($s =~ tr/\n//);
    return $keep . ("\n" x $nl);
}

sub strip {
    my ($t) = @_;
    $t =~ s{
          (//(?:[^\n\\]|\\.|\\\n)*)
        | (/\*.*?\*/)
        | (\b(?:u8|u|U|L)?R"([^()\\\s"]{0,16})\(.*?\)\4")
        | (@?(?:\b(?:u8|u|U|L))?"(?:[^"\\\n]|\\.)*")
        | ((?<![\w])(?:u8|u|U|L)?\x27(?:[^\x27\\\n]|\\.)*\x27)
    }{
        defined $1 ? blank($1, " ")
      : defined $2 ? blank($2, " ")
      : defined $3 ? blank($3, "\"\"")
      : defined $5 ? blank($5, "\"\"")
      : blank($6, "\x27\x27")
    }gexs;
    return $t;
}

sub allowed {
    my ($raw, $token) = @_;
    return 0 unless $raw =~ m{(?://|/\*).*?audit:allow\(([^)]*)\)};
    my $want = $1;
    my $norm = sub { my $s = shift; $s =~ s/^\s+|\s+$//g; $s =~ s/[(:]+\z//; return $s };
    return $norm->($want) eq $norm->($token);
}

my $violations = 0;
for my $path (@files) {
    open(my $fh, "<", $path) or next;
    local $/;
    my $raw_all = <$fh>;
    close $fh;
    my $clean_all = strip($raw_all);
    my @raw = split /\n/, $raw_all, -1;
    my @clean = split /\n/, $clean_all, -1;
    my $rel = $path;
    $rel =~ s{^\Q$root\E/*}{};
    for my $i (0 .. $#clean) {
        my $line = $clean[$i];
        next if $line =~ /^\s*#\s*(?:include|import)\b/;
        my $orig = defined $raw[$i] ? $raw[$i] : "";
        for my $rule (@rules) {
            my ($token, $re) = @$rule;
            my $hit = 0;
            while ($line =~ /$re/g) {
                if ($token eq "delete") {
                    my $prefix = substr($line, 0, $-[0]);
                    if ($prefix =~ /=\s*\z/) { next }
                    if ($prefix =~ /^\s*\z/ && $i > 0 && $clean[$i - 1] =~ /=\s*\z/) { next }
                }
                $hit = 1;
                last;
            }
            next unless $hit;
            next if allowed($orig, $token);
            (my $trim = $orig) =~ s/^\s+|\s+$//g;
            print "$rel:", $i + 1, ": banned \x27$token\x27: $trim\n";
            $violations++;
        }
    }
}

if ($violations) {
    print "audit_zerocopy: $violations violation(s)\n";
    exit 1;
}
print "audit_zerocopy: OK (", scalar(@files), " files scanned)\n";
exit 0;
' "$root"
