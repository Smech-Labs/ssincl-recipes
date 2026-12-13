#!/usr/bin/perl
# gen-recipes.pl: write Ur recipes (rolling/<name>/recipe.toml) for a list of Debian
# source package names, from UPSTREAM sources only.
#
#   * The list of names and the dependency data come from the Debian sid indices
#     (Sources.xz, Packages.xz). Nothing is taken from Debian's packaging: no
#     salsa.debian.org, no Vcs-* fields, no Debian-repacked orig tarballs (Salsa
#     trees are modified KDE sources; Smech: ignore them).
#   * The upstream URL is found by trying candidates per project family (KDE, Qt,
#     GNU, GNOME, freedesktop, X.Org, GitHub, GitLab, PyPI) and checking that they
#     answer. A package that no candidate resolves goes to tools/unresolved.tsv.
#   * The sha256 is computed from the tarball itself; license_hint comes from
#     licensecheck over the top-level license files (NOASSERTION when it finds none).
#   * Resumable: finished packages are cached in upstream/gen-cache/results.tsv.
#
# Usage: gen-recipes.pl [--only a,b,c] [--limit N] [--list FILE]
# License: GPL-3.0-or-later (recipe tooling).
use strict;
use warnings;
use JSON::PP;
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir);
use File::Basename qw(dirname);

my $ROOT  = '/home/smech/ssincl';
my $REC   = "$ROOT/ssincl-recipes";
my $CACHE = "$ROOT/upstream/gen-cache";
my $LIST  = "$REC/closure/kde-plasma-desktop.debian-sid.sources.txt";
my ($only, $limit) = (undef, 0);
while (@ARGV) {
    my $a = shift @ARGV;
    if    ($a eq '--only')  { $only  = { map { $_ => 1 } split /,/, shift @ARGV } }
    elsif ($a eq '--limit') { $limit = shift @ARGV }
    elsif ($a eq '--list')  { $LIST  = shift @ARGV }
    else { die "unknown argument $a\n" }
}
make_path($CACHE, "$REC/tools");
$| = 1;

# Debian source name -> the name our recipe already has (hand-written recipes).
my %ALIAS = (
    'xz-utils' => 'xz', 'libzstd' => 'zstd',
    # Debian names with a version or dot in them; Ur recipe names allow only [A-Za-z0-9_+-].
    'boost1.92' => 'boost', 'db5.3' => 'db', 'glib2.0' => 'glib', 'gpgme1.0' => 'gpgme',
    'gst-plugins-base1.0' => 'gst-plugins-base', 'gst-plugins-good1.0' => 'gst-plugins-good',
    'gstreamer1.0' => 'gstreamer', 'gtk+3.0' => 'gtk3', 'libpng1.6' => 'libpng', 'libusb-1.0' => 'libusb',
    'lua5.5' => 'lua', 'pango1.0' => 'pango', 'pci.ids' => 'pciids', 'python3.14' => 'python', 'usb.ids' => 'usbids',
);
# Debian packaging-only build dependencies: never a recipe.
my $PACKAGING = qr/^(debhelper|debhelper-compat|dh-|dpkg-dev|devscripts|quilt|lintian|dh-exec|po-debconf|gettext-base$|autotools-dev|pkgconf$|pkg-config$|dwz|fakeroot)/;

# ---------------------------------------------------------------- indices
sub fetch_index {
    my ($url, $file) = @_;
    return if -s $file && (-M $file) < 1;
    print "fetching $url\n";
    system('curl', '-sSL', '--max-time', '900', '-o', $file, $url) == 0 or die "index download failed: $url\n";
}
fetch_index('https://deb.debian.org/debian/dists/sid/main/source/Sources.xz',            "$CACHE/Sources.xz");
fetch_index('https://deb.debian.org/debian/dists/sid/main/binary-amd64/Packages.xz',     "$CACHE/Packages.xz");

sub paragraphs {
    my ($file, $cb) = @_;
    open(my $fh, '-|', 'xz', '-dc', $file) or die "xz $file: $!";
    local $/ = "";
    while (my $p = <$fh>) {
        my (%f, $k);
        for my $line (split /\n/, $p) {
            if ($line =~ /^(\S+?):\s?(.*)$/) { $k = $1; $f{$k} = $2 }
            elsif (defined $k) { $f{$k} .= "\n$line" }
        }
        $cb->(\%f);
    }
    close $fh;
}

my (%src, %bin2src, %bindesc);
paragraphs("$CACHE/Sources.xz", sub {
    my $f = shift;
    my $n = $f->{Package} or return;
    $src{$n} = $f;
});
paragraphs("$CACHE/Packages.xz", sub {
    my $f = shift;
    my $b = $f->{Package} or return;
    my $s = $f->{Source} // $b;
    $s =~ s/\s.*//;
    $bin2src{$b} = $s;
    $bindesc{$b} = $f->{Description} // '';
});
print scalar(keys %src), " sources, ", scalar(keys %bin2src), " binaries in sid\n";

open(my $lf, '<', $LIST) or die "$LIST: $!";
my @want = grep { length } map { chomp; $_ } <$lf>;
close $lf;
my %WANT = map { ($ALIAS{$_} // $_) => 1 } @want;

# ---------------------------------------------------------------- helpers
sub upstream_version {
    my $v = shift;
    $v =~ s/^\d+://;
    $v =~ s/-[^-]+$// if $v =~ /-/;
    return ($v, 0) if $v =~ /[+~](git|svn|hg|bzr|cvs|really|snapshot)/i || $v =~ /~/;
    $v =~ s/\+(dfsg|ds|repack|debian|reduced|ds-|dfsg\.)\d*(\.\d+)*$//i;
    $v =~ s/\+(dfsg|ds)\d*$//i;
    return ($v, 1);
}

sub http_ok {
    my $url = shift;
    return 0 if $url =~ m{salsa\.debian\.org|deb\.debian\.org|debian\.org/debian};   # never Debian's trees
    my $code = `curl -sL -m 25 -r 0-0 -o /dev/null -w '%{http_code}' '$url' 2>/dev/null`;
    select(undef, undef, undef, 0.35);   # be polite to every host
    return $code =~ /^(200|206)$/;
}

sub homepage { my $h = $src{$_[0]}{Homepage} // ''; $h =~ s/\s.*//; return $h }

sub candidates {
    my ($n, $v, $home) = @_;
    my @c;
    my ($maj, $min) = split /\./, $v;
    my $mm = defined $min ? "$maj.$min" : $maj;
    my @ext = qw(tar.xz tar.gz tar.bz2 tar.lz tar.zst);

    # Qt
    if ($n =~ /^qt6-(.+)$/) {
        my $m = $1; $m = "5compat" if $m eq '5compat';
        my $qn = "qt$m";
        push @c, "https://download.qt.io/official_releases/qt/$mm/$v/submodules/$qn-everywhere-src-$v.tar.xz";
        push @c, "https://download.qt.io/official_releases/qt/$mm/$v/submodules/$qn-everywhere-opensource-src-$v.tar.xz";
    }
    # KDE
    my $kde = ($home =~ /kde\.org|kde\.|plasma/i) || $n =~ /^(k|plasma|kde|libk|breeze|oxygen|sddm-kcm|kirigami|baloo|solid|sonnet|purpose|prison|bluedevil|powerdevil|kwin|kscreen|kmenuedit|ksystemstats|libplasma|layer-shell|aurorae|milou|xdg-desktop-portal-kde|drkonqi|polkit-kde|print-manager|systemsettings|spectacle|dolphin|konsole|kate|okular|gwenview|ark|kdeconnect)/;
    if ($kde) {
        my $fw = "$maj.$min";
        for my $e (qw(tar.xz)) {
            push @c, "https://download.kde.org/stable/plasma/$v/$n-$v.$e";
            push @c, "https://download.kde.org/stable/frameworks/$fw/$n-$v.$e";
            push @c, "https://download.kde.org/stable/frameworks/$fw/portingAids/$n-$v.$e";
            push @c, "https://download.kde.org/stable/release-service/$v/src/$n-$v.$e";
            push @c, "https://download.kde.org/stable/$n/$v/$n-$v.$e";
            push @c, "https://download.kde.org/stable/$n/$n-$v.$e";
        }
        (my $nk = $n) =~ s/^kf6-//;
        if ($nk ne $n) { push @c, "https://download.kde.org/stable/frameworks/$maj.$min/$nk-$v.tar.xz" }
    }
    # GNU
    if ($home =~ m{gnu\.org/software/([^/]+)}) {
        my $g = $1;
        push @c, map { "https://ftp.gnu.org/gnu/$g/$n-$v.$_" } @ext;
        push @c, map { "https://ftp.gnu.org/gnu/$g/$g-$v.$_" } @ext;
    }
    # GNOME
    if ($home =~ m{gnome\.org} || $n =~ /^(glib|gtk|gdk|gobject|pango|atk|at-spi|gsettings|dconf|libsoup|libsecret|libxml2|libxslt|gvfs|evolution)/) {
        (my $g = $n) =~ s/-?\d+(\.\d+)*$//;
        push @c, "https://download.gnome.org/sources/$g/$mm/$g-$v.tar.xz";
        push @c, "https://download.gnome.org/sources/$g/$maj/$g-$v.tar.xz";
    }
    # X.Org
    if ($home =~ m{x\.org|freedesktop\.org/wiki/Software/(xlibs|xcb)} || $n =~ /^(libx|xorg|xkb|x11|xcb|libxcb|xcb-util|xkeyboard|xserver)/) {
        for my $d (qw(lib proto xcb app data driver font util xserver)) {
            push @c, map { "https://www.x.org/releases/individual/$d/$n-$v.$_" } qw(tar.xz tar.gz);
            push @c, map { "https://xcb.freedesktop.org/dist/$n-$v.$_" } qw(tar.xz tar.gz) if $d eq 'xcb';
        }
    }
    # freedesktop.org
    if ($home =~ m{freedesktop\.org/(?:wiki/)?(?:Software/)?([^/]+)}) {
        my $s = $1;
        push @c, map { "https://www.freedesktop.org/software/$s/releases/$n-$v.$_" } @ext;
        push @c, map { "https://www.freedesktop.org/software/$s/$n-$v.$_" } @ext;
    }
    # GitLab (freedesktop, GNOME, others) and GitHub homepages
    if ($home =~ m{^https?://(gitlab\.[^/]+)/([^?#]+?)/?$} && $home !~ /salsa\.debian\.org/) {
        my ($h, $path) = ($1, $2);
        (my $r = $path) =~ s{.*/}{};
        push @c, "https://$h/$path/-/archive/$v/$r-$v.tar.gz", "https://$h/$path/-/archive/v$v/$r-v$v.tar.gz";
    }
    if ($home =~ m{^https?://github\.com/([^/]+)/([^/#?]+)}) {
        my ($o, $r) = ($1, $2); $r =~ s/\.git$//;
        push @c, "https://github.com/$o/$r/archive/refs/tags/v$v.tar.gz", "https://github.com/$o/$r/archive/refs/tags/$v.tar.gz",
                 "https://github.com/$o/$r/archive/refs/tags/$r-$v.tar.gz", "https://github.com/$o/$r/archive/refs/tags/release-$v.tar.gz";
    }
    # homepage directory listings and the usual spellings
    if ($home =~ m{^https?://} && $home !~ /salsa\.debian\.org/) {
        (my $h = $home) =~ s{/+$}{};
        (my $up = $n) =~ s/^lib(?=[a-z])//;
        push @c, map { "$h/$n-$v.$_" } @ext;
        push @c, map { "$h/download/$n-$v.$_" } @ext;
        push @c, map { "$h/releases/$n-$v.$_" } @ext;
        push @c, map { "$h/dist/$n-$v.$_" } @ext;
    }
    # SourceForge-style and kernel.org names are left to a second pass.
    return @c;
}

# ---- Alpine aports URL hints -------------------------------------------------------------------
# Only the URL shape is taken from an APKBUILD `source=` line (and the Alpine version as a fallback);
# the tarball is still downloaded and hashed here. No recipe, patch or checksum is copied.
my $APORTS = $ENV{APORTS} // '/home/smech/ssincl/upstream/aports';
my %AP;                                    # dir name => [pkgver, [url templates]]
sub load_aports {
    return if %AP;
    for my $repo (qw(main community testing)) {
        for my $f (glob("$APORTS/$repo/*/APKBUILD")) {
            (my $d = $f) =~ s{.*/([^/]+)/APKBUILD$}{$1};
            open(my $fh, '<', $f) or next; local $/; my $t = <$fh>; close $fh;
            my %v;
            while ($t =~ /^(\w+)=(["']?)([^\n"']*)\2\s*$/mg) { $v{$1} //= $3 }
            next unless defined $v{pkgver};
            my ($blk) = $t =~ /^source=(?:"([^"]*)"|'([^']*)')/ms; $blk //= ($t =~ /^source='([^']*)'/ms)[0];
            next unless defined $blk;
            my @u;
            for my $tok (split /\s+/, $blk) {
                $tok =~ s/^[^\s:]+::(?=https?:)//;                 # name::url
                next unless $tok =~ m{^https?://};
                next if $tok =~ /\.(patch|diff|asc|sig|sha\d*)$/;
                push @u, $tok;
            }
            next unless @u;
            $v{pkgname} //= $d;
            $AP{$d} = [$v{pkgver}, [@u], {%v}];
        }
    }
}
sub ap_expand {
    my ($u, $ver, $vars) = @_;
    my %v = (%$vars, pkgver => $ver);
    for (1..3) {
        $u =~ s/\$\{(\w+)%%([^}]*)\}/my $x = $v{$1} \/\/ ''; my $p = $2; $p =~ s{\*}{.*}g; $x =~ s{$p$}{}; $x/ge;
        $u =~ s/\$\{(\w+)%([^}]*)\}/my $x = $v{$1} \/\/ ''; my $p = $2; $p =~ s{\*}{.*?}g; $x =~ s{$p$}{}; $x/ge;
        $u =~ s/\$\{(\w+)\}/$v{$1} \/\/ ''/ge;
        $u =~ s/\$(\w+)/$v{$1} \/\/ ''/ge;
    }
    return $u;
}
sub aports_candidates {
    my @names = grep { defined && length } @_[0,1];
    my $v = $_[2];
    load_aports();
    my (%seen, @c);
    for my $n (@names) {
        (my $a = $n) =~ s/^lib(?=[a-z])//; (my $b = $n) =~ s/-?\d+(\.\d+)*$//;
        for my $k ($n, $a, $b, "lib$n") {
            my $e = $AP{$k} or next;
            for my $ver ($v, $e->[0]) {
                for my $t (@{ $e->[1] }) {
                    my $u = ap_expand($t, $ver, $e->[2]);
                    next if $u =~ /\$|\{/;
                    push @c, $u unless $seen{$u}++;
                }
            }
        }
    }
    return @c;
}
# ------------------------------------------------------------------------------------------------

sub pypi {
    my ($n, $v) = @_;
    my $p;
    if    ($n =~ /^python-(.+)$/)                               { $p = $1 }
    elsif (($src{$n}{Homepage} // '') =~ m{pypi\.org})          { $p = $n }
    else                                                        { return }
    for my $name ($p, do { (my $x = $p) =~ tr/_/-/; $x }, do { (my $x = $p) =~ tr/-/_/; $x }) {
        my $js = `curl -sL -m 25 'https://pypi.org/pypi/$name/$v/json' 2>/dev/null`;
        select(undef, undef, undef, 0.35);
        my $d = eval { decode_json($js) } or next;
        for my $u (@{ $d->{urls} // [] }) {
            next unless ($u->{packagetype} // '') eq 'sdist';
            return ($u->{url}, $u->{digests}{sha256});
        }
    }
    return;
}

sub download_and_hash {
    my ($url, $dest) = @_;
    return 0 unless system('curl', '-sSL', '--max-time', '3600', '--retry', '2', '-o', $dest, $url) == 0 && -s $dest;
    open(my $fh, '<:raw', $dest) or return 0;
    my $sha = Digest::SHA->new(256);
    $sha->addfile($fh);
    close $fh;
    return $sha->hexdigest;
}

sub license_of {
    my $tarball = shift;
    my $dir = tempdir(CLEANUP => 1, DIR => $CACHE);
    system("tar -xf '$tarball' -C '$dir' --wildcards --no-wildcards-match-slash --strip-components=1 '*/COPYING*' '*/LICENSE*' '*/LICENCE*' '*/LICENSES/*' >/dev/null 2>&1");
    # REUSE layout (KDE, Qt, ...): LICENSES/<SPDX-id>.txt, already SPDX-correct.
    my @reuse = sort map { m{([^/]+?)(?:\.txt)?$} ? $1 : () } grep { -f } glob("$dir/LICENSES/*");
    @reuse = grep { !/^(LicenseRef-.*|Qt-.*)$/ } @reuse;
    if (@reuse) { return join(' AND ', @reuse[0 .. ($#reuse > 7 ? 7 : $#reuse)]) }
    my @files = grep { -f } glob("$dir/COPYING* $dir/LICENSE* $dir/LICENCE*");
    return 'NOASSERTION' unless @files;
    my %seen;
    my $out = `licensecheck --shortname-scheme=spdx --machine @{[ join ' ', map { "'$_'" } @files ]} 2>/dev/null`;
    for my $line (split /\n/, $out) {
        my (undef, $lic) = split /\t/, $line;
        next unless defined $lic && $lic !~ /^(UNKNOWN|\*No copyright\*)/i;
        for my $one (grep { length && !/^(and|or)$/i } split /\s+(?:and|AND)\s+/, $lic) {
            $seen{ spdx_norm($one) }++;
        }
    }
    my @l = sort keys %seen;
    return 'NOASSERTION' unless @l;
    return join(' AND ', @l[0 .. ($#l > 5 ? 5 : $#l)]);
}

# licensecheck's spdx scheme prints GPL-2, GPL-2+, LGPL-2.1, ...; spell them as SPDX ids.
sub spdx_norm {
    my $l = shift;
    return "$1-$2.0-or-later" if $l =~ /^(A?GPL)-(\d)\+$/;
    return "$1-$2.0-only"     if $l =~ /^(A?GPL)-(\d)$/;
    return "$1-$2-or-later"   if $l =~ /^(LGPL)-(\d(?:\.\d)?)\+$/;
    return "$1-$2-only"       if $l =~ /^(LGPL)-(\d(?:\.\d)?)$/;
    return $l;
}

sub toml_str { my $s = shift; $s =~ s/\\/\\\\/g; $s =~ s/"/\\"/g; $s =~ s/[\r\n]+/ /g; return $s }
sub toml_ml  { my $s = shift; $s =~ s/\\/\\\\/g; $s =~ s/"""/""\\"/g; return $s }

sub deps_of {
    my $n = shift;
    my $f = $src{$n} or return ([], []);
    my %need; my %host;
    for my $field (qw(Build-Depends Build-Depends-Arch)) {
        for my $item (split /,/, $f->{$field} // '') {
            $item =~ s/^\s+|\s+$//g;
            $item =~ s/\|.*//;                 # first alternative
            $item =~ s/\(.*?\)//g;  $item =~ s/\[.*?\]//g;  $item =~ s/<.*?>//g;
            $item =~ s/:\S+//;  $item =~ s/\s+//g;
            next unless length $item;
            my $s = $bin2src{$item} // $item;
            $s = rname($s);                    # hand-written alias, or the KDE/Qt recipe name (kf6-kio -> kio)
            next if $s eq $n || $s =~ $PACKAGING || $item =~ $PACKAGING;
            if ($WANT{$s}) { $need{$s} = 1 } else { $host{$s} = 1 }
        }
    }
    return ([sort keys %need], [sort keys %host]);
}


# ---------------------------------------------------------------- KDE / Qt: everything they release
# "Always the latest, on the fly": every run lists download.kde.org and download.qt.io, takes the newest
# Plasma, Frameworks, Gear (release-service) and Qt, and (re)writes a recipe for EVERY tarball those
# release directories hold, not only the ones in the Debian closure. A recipe still pins version + sha256
# (the tooling requires pinned sources), so a re-run is what moves them forward.
sub get_page { my $u = shift; my $t = `curl -sL -m 90 '$u' 2>/dev/null`; select(undef, undef, undef, 0.35); return $t // '' }
sub hrefs    { my $t = get_page($_[0]); return $t =~ /href="([^"?#]+)"/g }
sub vkey     { join '.', map { sprintf '%06d', $_ } split /\./, $_[0] }
sub vmax     { my @v = sort { vkey($a) cmp vkey($b) } @_; return $v[-1] }

my %U;    # recipe name => [version, url, train]
sub kde_universe {
    my %u;
    # [version, newest url (informational), train, rolling spec]. The recipe is written from the spec:
    # no version, no sha256; Ur resolves the newest release when it builds (see docs/design/rolling-sources.md).
    my $add = sub { my ($name, $ver, $url, $train, $roll) = @_; $u{$name} //= [$ver, $url, $train, $roll] };
    # Plasma: one directory per release, one tarball per component.
    my @p = map { m{^(\d+\.\d+\.\d+)/$} ? $1 : () } hrefs('https://download.kde.org/stable/plasma/');
    if (@p) {
        my $v = vmax(@p);
        for my $h (hrefs("https://download.kde.org/stable/plasma/$v/")) {
            next unless $h =~ /^(.+)-\Q$v\E\.tar\.xz$/;
            my $nm = $1;
            $add->($nm, $v, "https://download.kde.org/stable/plasma/$v/$h", "Plasma $v", {
                steps => [ { index => 'https://download.kde.org/stable/plasma/', suffix => '/' } ],
                url   => "https://download.kde.org/stable/plasma/{1}/$nm-{1}.tar.xz" });
        }
    }
    # Frameworks: newest series directory, then the component's newest tarball inside it.
    my @f = map { m{^(\d+\.\d+)/$} ? $1 : () } hrefs('https://download.kde.org/stable/frameworks/');
    if (@f) {
        my $d = vmax(@f);
        for my $h (hrefs("https://download.kde.org/stable/frameworks/$d/")) {
            next unless $h =~ /^([A-Za-z0-9_+-]+)-(\d+\.\d+\.\d+)\.tar\.xz$/;
            my ($nm, $vv) = ($1, $2);
            $add->($nm, $vv, "https://download.kde.org/stable/frameworks/$d/$h", "Frameworks $d", {
                steps => [ { index => 'https://download.kde.org/stable/frameworks/', suffix => '/' },
                           { index => 'https://download.kde.org/stable/frameworks/{1}/', prefix => "$nm-", suffix => '.tar.xz' } ],
                url   => "https://download.kde.org/stable/frameworks/{1}/$nm-{2}.tar.xz" });
        }
    }
    # Gear (release-service): newest release directory, then <app>/src.
    my @g = map { m{^(\d+\.\d+\.\d+)/$} ? $1 : () } hrefs('https://download.kde.org/stable/release-service/');
    if (@g) {
        my $v = vmax(@g);
        for my $h (hrefs("https://download.kde.org/stable/release-service/$v/src/")) {
            next unless $h =~ /^([A-Za-z0-9_+-]+)-(\d+\.\d+\.\d+)\.tar\.xz$/;
            my ($nm, $vv) = ($1, $2);
            $add->($nm, $vv, "https://download.kde.org/stable/release-service/$v/src/$h", "Gear $v", {
                steps => [ { index => 'https://download.kde.org/stable/release-service/', suffix => '/' },
                           { index => 'https://download.kde.org/stable/release-service/{1}/src/', prefix => "$nm-", suffix => '.tar.xz' } ],
                url   => "https://download.kde.org/stable/release-service/{1}/src/$nm-{2}.tar.xz" });
        }
    }
    # Qt 6 (all submodules)
    my @q = map { m{^(6\.\d+)/$} ? $1 : () } hrefs('https://download.qt.io/official_releases/qt/');
    if (@q) {
        my $mm = vmax(@q);
        my @pv = map { m{^(\Q$mm\E\.\d+)/$} ? $1 : () } hrefs("https://download.qt.io/official_releases/qt/$mm/");
        if (@pv) {
            my $v = vmax(@pv);
            for my $h (hrefs("https://download.qt.io/official_releases/qt/$mm/$v/submodules/")) {
                next unless $h =~ /^(qt[a-z0-9]+)-everywhere-(?:opensource-)?src-\Q$v\E\.tar\.xz$/;
                my $sub = $1;
                (my $name = $sub) =~ s/^qt/qt6-/;
                $add->($name, $v, "https://download.qt.io/official_releases/qt/$mm/$v/submodules/$h", "Qt $v", {
                    steps => [ { index => 'https://download.qt.io/official_releases/qt/', suffix => '/', starts_with => '6.' },
                               { index => 'https://download.qt.io/official_releases/qt/{1}/', suffix => '/', starts_with => '{1}.' },
                               { index => 'https://download.qt.io/official_releases/qt/{1}/{2}/submodules/', prefix => "$sub-everywhere-src-", suffix => '.tar.xz' } ],
                    url   => "https://download.qt.io/official_releases/qt/{1}/{2}/submodules/$sub-everywhere-src-{3}.tar.xz" });
            }
        }
    }
    return %u;
}
%U = kde_universe();
my %trains; $trains{ $_->[2] }++ for values %U;
print "KDE/Qt newest releases: ", scalar(keys %U), " tarballs  (", join(', ', map { "$_: $trains{$_}" } sort keys %trains), ")\n";

# Debian source name -> the recipe name (hand-written aliases, then the KDE/Qt universe, kf6- prefix dropped)
sub rname { my $n = shift; return $ALIAS{$n} if $ALIAS{$n}; return $n if $U{$n}; (my $k = $n) =~ s/^kf6-//; return $k if $U{$k}; return $n }
my %DEB;                                   # recipe name -> Debian source name
$DEB{ rname($_) } //= $_ for @want;
my @targets = do { my %s; grep { !$s{$_}++ } ((map { rname($_) } @want), sort keys %U) };
%WANT = map { ($_ => 1) } @targets;

# ---------------------------------------------------------------- main
my %done;
my $res = "$CACHE/results.tsv";
if (open(my $rf, '<', $res)) { while (<$rf>) { chomp; my @f = split /\t/; $done{$f[1]} = [@f] } close $rf }
open(my $rw, '>>', $res) or die;
open(my $un, '>>', "$REC/tools/unresolved.tsv") or die;
$rw->autoflush(1); $un->autoflush(1);

my (%inreg, %inlic);
if (open(my $r, '<', "$REC/registry.toml")) { while (<$r>) { $inreg{$1} = 1 if m{^path = "(rolling/[^"]+)"} } close $r }
if (open(my $r, '<', "$REC/LICENSES.tsv"))  { while (<$r>) { $inlic{$1} = 1 if m{^([^\t]+)\t} } close $r }

sub emit {
    my ($n, $v, $url, $sha, $lic, $home, $short, $long, $need, $host, $roll) = @_;
    my $dir = "$REC/rolling/$n";
    make_path($dir);
    open(my $o, '>', "$dir/recipe.toml") or die "$dir: $!";
    print $o "[recipe]\nname = \"$n\"\nversion = \"" . toml_str($roll ? 'rolling' : $v) . "\"\nrelease = 1\n";
    print $o "description = \"" . toml_str($short) . "\"\n";
    print $o "homepage = \"" . toml_str($home) . "\"\n" if $home;
    print $o "license_hint = \"" . toml_str($lic) . "\"\n";
    print $o "summary = \"\"\"\n" . toml_ml($long) . "\n\"\"\"\n\n";
    if ($roll) {
        # No pin: Ur resolves the newest release when it builds. To pin (a stable distribution), add
        # `pin = [...]` and `sha256 = "..."` to [source.rolling]; every build prints the exact lines.
        print $o "[[source]]\nname = \"$n\"\nunpack_to = \".\"\n\n[source.rolling]\nsteps = [\n";
        for my $s (@{ $roll->{steps} }) {
            my @kv = ("index = \"" . toml_str($s->{index}) . "\"");
            push @kv, "prefix = \"" . toml_str($s->{prefix}) . "\""         if length($s->{prefix} // '');
            push @kv, "suffix = \"" . toml_str($s->{suffix}) . "\""         if length($s->{suffix} // '');
            push @kv, "starts_with = \"" . toml_str($s->{starts_with}) . "\"" if length($s->{starts_with} // '');
            print $o "  { " . join(', ', @kv) . " },\n";
        }
        print $o "]\nurl = \"" . toml_str($roll->{url}) . "\"\n\n";
    } else {
        print $o "[[source]]\nname = \"$n\"\nurl = \"" . toml_str($url) . "\"\nsha256 = \"$sha\"\nunpack_to = \".\"\n\n";
    }
    print $o "[build_deps]\nneeded = [" . join(', ', map { "\"$_\"" } @$need) . "]\nhost_only = [" . join(', ', map { "\"$_\"" } @$host) . "]\n";
    close $o;
    unless ($inlic{"rolling/$n/recipe.toml"}++) {
        open(my $l, '>>', "$REC/LICENSES.tsv") or die;
        print $l "rolling/$n/recipe.toml\tGPL-3.0-or-later\tyes\tLICENSE\tSmech Labs\n"; close $l;
    }
    unless ($inreg{"rolling/$n"}++) {
        open(my $g, '>>', "$REC/registry.toml") or die;
        print $g "\n[[recipe]]\npath = \"rolling/$n\"\n"; close $g;
    }
}

my ($made, $skipped, $failed) = (0, 0, 0);
TARGET: for my $n (@targets) {
    last if $limit && ($made + $failed) >= $limit;
    my $deb = $DEB{$n};
    next if $only && !$only->{$n} && !($deb && $only->{$deb});
    my $u = $U{$n};
    my $recipe = "$REC/rolling/$n/recipe.toml";
    if (!$u && -e $recipe) { $skipped++; next }                 # hand-written or already generated
    if ($n !~ /^[A-Za-z0-9_+-]+$/) { print $un "$n\t-\tinvalid recipe name\n"; $failed++; next }

    my ($v, $url, $sha, $lic, $train);
    my $f = $deb ? $src{$deb} : undef;
    my $home = $deb ? homepage($deb) : '';
    my $roll;
    if ($u) {
        ($v, $url, $train, $roll) = @$u;
        # A rolling recipe never needs regenerating: skip it once it exists in the rolling form.
        if (-e $recipe) { open(my $c, '<', $recipe); local $/; my $t = <$c>; close $c; if (index($t, '[source.rolling]') >= 0) { $skipped++; next } }
    } else {
        unless ($f) { print $un "$n\t-\tnot a source package in sid\n"; $failed++; next }
        my $clean;
        ($v, $clean) = upstream_version($f->{Version});
        if (!$clean) { print $un "$n\t$f->{Version}\tsnapshot version, needs a manual upstream pin\n"; $failed++; next }
    }

    if ($u)                  { $lic = 'NOASSERTION'; }          # rolling: nothing to download; the build's license scan fills this in
    elsif ($done{$n})        { (undef, undef, $url, $sha, $lic) = @{ $done{$n} }; }
    else {
        my $tmp = "$CACHE/dl-$$.tmp";
        {
            my ($purl, $psha) = pypi($deb, $v);
            if ($purl) { $url = $purl; $sha = $psha; download_and_hash($purl, $tmp) or ($url = undef) }
            unless ($url) {
                for my $c (candidates($deb, $v, $home), aports_candidates($deb, $n, $v)) {
                    next unless http_ok($c);
                    my $h = download_and_hash($c, $tmp) or next;
                    ($url, $sha) = ($c, $h);
                    last;
                }
            }
            unless ($url) { print $un "$n\t$v\tno candidate URL answered (homepage: $home)\n"; $failed++; unlink $tmp; next TARGET }   # (a plain `next` here only leaves the inner block)
        }
        $lic = license_of($tmp);
        unlink $tmp;
        print $rw join("\t", $deb // $n, $n, $url, $sha, $lic), "\n";
    }

    my ($need, $host) = $deb ? deps_of($deb) : ([], []);
    my ($short, $long);
    if ($deb) {
        # The description of the package that carries the source's own name, else the shortest binary name.
        my @bins = sort { length($a) <=> length($b) || $a cmp $b } grep { ($bin2src{$_} // '') eq $deb } keys %bin2src;
        my @pref = ((grep { $_ eq $deb || $_ eq "lib$deb" } @bins), @bins);
        # first binary whose one-line description says something (not just the package name)
        my ($first) = grep { (split /\n/, ($bindesc{$_} // ''))[0] // '' } ();
        for my $b (@pref) { my $l = (split /\n/, ($bindesc{$b} // ''))[0] // ''; if (length($l) > 12 && $l ne $b) { $first = $b; last } }
        $first //= $pref[0];
        my $desc = $bindesc{$first // ''} // '';
        my ($s, @l) = split /\n/, $desc;
        $short = $s // $n;
        $long = join "\n", map { my $l = $_; $l =~ s/^ //; $l = '' if $l eq '.'; $l } @l;
        $long = "$short\n" unless length $long;
    } else {
        $short = "$n, part of KDE $train.";  $short = "$n, part of $train." unless $train =~ /^(Plasma|Frameworks|Gear)/;
        $long  = "$n is released as part of $train. The recipe is generated from the upstream release directory.";
        $home  = $train =~ /^Qt/ ? 'https://www.qt.io/' : 'https://kde.org/';
    }
    $home ||= ($train && $train =~ /^Qt/) ? 'https://www.qt.io/' : '';
    # Never write a pinned recipe without a real url and sha256 (a broken recipe is worse than none).
    unless ($roll || (defined $url && length $url && defined $sha && $sha =~ /^[0-9a-f]{64}$/)) {
        print $un "$n\t$v\tinternal: no url/sha256 to write\n"; $failed++; next TARGET;
    }
    emit($n, $v, $url, $sha, $lic, $home, $short, $long, $need, $host, $roll);
    $made++;
    print "ok  $n $v  $lic\n";
}
print "done: $made written, $skipped already current, $failed unresolved\n";
