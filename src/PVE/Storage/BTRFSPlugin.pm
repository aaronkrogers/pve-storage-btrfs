package PVE::Storage::BTRFSPlugin;

use strict;
use warnings;

use base qw(PVE::Storage::Plugin);

use Fcntl qw(S_ISDIR O_WRONLY O_CREAT O_EXCL);
use File::Basename qw(basename dirname);
use File::Path qw(mkpath);
use IO::Dir;
use POSIX qw(EEXIST);
use Time::Local qw(timegm);

use PVE::Tools qw(run_command dir_glob_foreach);

use PVE::Storage::Common;
use PVE::Storage::DirPlugin;

use constant {
    BTRFS_FIRST_FREE_OBJECTID => 256,
    FS_NOCOW_FL => 0x00800000,
    FS_IOC_GETFLAGS => 0x40086602,
    FS_IOC_SETFLAGS => 0x80086601,
    BTRFS_MAGIC => 0x9123683e,
};

# Configuration (similar to DirPlugin)

sub type {
    return 'btrfs';
}

sub plugindata {
    return {
        content => [
            {
                images => 1,
                'vm-vol' => 1,
                'vm-state' => 1,
                rootdir => 1,
                'ct-vol' => 1,
                vztmpl => 1,
                iso => 1,
                backup => 1,
                snippets => 1,
                none => 1,
                import => 1,
            },
            { images => 1, rootdir => 1 },
        ],
        format => [{ raw => 1, subvol => 1 }, 'raw'],
        'advanced-properties' => {
            preallocation => 1,
        },
        'hidden-properties' => {
            'create-base-path' => 1,
            'create-subdirs' => 1,
            format => 1,
            is_mountpoint => 1,
            mkdir => 1,
            nocow => 1,
            shared => 1,
        },
        'sensitive-properties' => {},
    };
}

sub properties {
    return {
        nocow => {
            title => "Set NOCOW Flag",
            description => "Set the NOCOW flag on files."
                . " Disables data checksumming and causes data errors to be unrecoverable from"
                . " while allowing direct I/O. Only use this if data does not need to be any more"
                . " safe than on a single ext4 formatted disk with no underlying raid system.",
            type => 'boolean',
            default => 0,
        },
    };
}

sub options {
    return {
        path => { fixed => 1 },
        nodes => { optional => 1 },
        shared => { optional => 1 },
        disable => { optional => 1 },
        'prune-backups' => { optional => 1 },
        'max-protected-backups' => { optional => 1 },
        content => { optional => 1 },
        format => { optional => 1 },
        is_mountpoint => { optional => 1 },
        nocow => { optional => 1 },
        mkdir => { optional => 1 },
        'create-base-path' => { optional => 1 },
        'create-subdirs' => { optional => 1 },
        preallocation => { optional => 1 },
        # TODO: The new variant of mkdir with  `populate` vs `create`...
    };
}

# Storage implementation
#
# We use the same volume names are directory plugins, but map *raw* disk image file names into a
# subdirectory.
#
# `vm-VMID-disk-ID.raw`
#   -> `images/VMID/vm-VMID-disk-ID/disk.raw`
#   where the `vm-VMID-disk-ID/` subdirectory is a btrfs subvolume

# Reuse `DirPlugin`'s `check_config`. This simply checks for invalid paths.
sub check_config {
    my ($self, $sectionId, $config, $create, $skipSchemaCheck) = @_;
    return PVE::Storage::DirPlugin::check_config($self, $sectionId, $config, $create,
        $skipSchemaCheck);
}

my sub getfsmagic($) {
    my ($path) = @_;
    # The field type sizes in `struct statfs` are defined in a rather annoying way, and we only
    # need the first field, which is a `long` for our supported platforms.
    # Should be moved to pve-rs, so this can be the problem of the `libc` crate ;-)
    # Just round up and extract what we need:
    my $buf = pack('x160');
    if (0 != syscall(&PVE::Syscall::SYS_statfs, $path, $buf)) {
        die "statfs on '$path' failed - $!\n";
    }

    return unpack('L!', $buf);
}

my sub assert_btrfs($) {
    my ($path) = @_;
    die "'$path' is not a btrfs file system\n"
        if getfsmagic($path) != BTRFS_MAGIC;
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    my $path = $scfg->{path};
    $class->config_aware_base_mkdir($scfg, $path);

    my $mp = PVE::Storage::DirPlugin::parse_is_mountpoint($scfg);
    if (defined($mp) && !PVE::Storage::DirPlugin::path_is_mounted($mp, $cache->{mountdata})) {
        die "unable to activate storage '$storeid' - directory is expected to be a mount point but"
            . " is not mounted: '$mp'\n";
    }

    assert_btrfs($path); # only assert this stuff now, ensures $path is there and better UX

    $class->SUPER::activate_storage($storeid, $scfg, $cache);
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;
    return PVE::Storage::DirPlugin::status($class, $storeid, $scfg, $cache);
}

sub get_volume_attribute {
    my ($class, $scfg, $storeid, $volname, $attribute) = @_;
    return PVE::Storage::DirPlugin::get_volume_attribute($class, $scfg, $storeid, $volname,
        $attribute);
}

sub update_volume_attribute {
    my ($class, $scfg, $storeid, $volname, $attribute, $value) = @_;
    return PVE::Storage::DirPlugin::update_volume_attribute(
        $class, $scfg, $storeid, $volname, $attribute, $value,
    );
}

# croak would not include the caller from within this module
sub __error {
    my ($msg) = @_;
    my (undef, $f, $n) = caller(1);
    die "$msg at $f: $n\n";
}

# Given a name (eg. `vm-VMID-disk-ID.raw`), take the part up to the format suffix as the name of
# the subdirectory (subvolume).
sub raw_name_to_dir($) {
    my ($raw) = @_;

    # For the subvolume directory Strip the `.<format>` suffix:
    if ($raw =~ /^(.*)\.raw$/) {
        return $1;
    }

    __error "internal error: bad disk name: $raw";
}

sub raw_file_to_subvol($) {
    my ($file) = @_;

    if ($file =~ m|^(.*)/disk\.raw$|) {
        return "$1";
    }

    __error "internal error: bad raw path: $file";
}

sub filesystem_path {
    my ($class, $scfg, $volname, $snapname) = @_;

    my ($vtype, $name, $vmid, undef, undef, $isBase, $format) = $class->parse_volname($volname);

    my $path = $class->get_subdir($scfg, $vtype);

    my $is_guest_volume = PVE::Storage::Common::is_guest_vtype($vtype);
    $path .= "/$vmid" if $is_guest_volume;

    if ($is_guest_volume && defined($format) && $format eq 'raw') {
        my $dir = raw_name_to_dir($name);
        if ($snapname) {
            $dir .= "\@$snapname";
        }
        $path .= "/$dir/disk.raw";
    } elsif ($is_guest_volume && defined($format) && $format eq 'subvol') {
        $path .= "/$name";
        if ($snapname) {
            $path .= "\@$snapname";
        }
    } else {
        $path .= "/$name";
    }

    return wantarray ? ($path, $vmid, $vtype) : $path;
}

sub btrfs_cmd {
    my ($class, $cmd, $outfunc) = @_;

    my $msg = '';
    my $func;
    if (defined($outfunc)) {
        $func = sub {
            my $part = &$outfunc(@_);
            $msg .= $part if defined($part);
        };
    } else {
        $func = sub { $msg .= "$_[0]\n" };
    }
    run_command(['btrfs', '-q', @$cmd], errmsg => "command 'btrfs @$cmd' failed", outfunc => $func);

    return $msg;
}

# NOTE: this function is currently boken, because btrfs_cmd uses '-q' so there will be no output.
#sub btrfs_get_subvol_id {
#    my ($class, $path) = @_;
#    my $info = $class->btrfs_cmd(['subvolume', 'show', '--', $path]);
#    if ($info !~ /^\s*(?:Object|Subvolume) ID:\s*(\d+)$/m) {
#	die "failed to get btrfs subvolume ID from: $info\n";
#    }
#    return $1;
#}

my sub chattr : prototype($$$) {
    my ($fh, $mask, $xor) = @_;

    my $flags = pack('L!', 0);
    ioctl($fh, FS_IOC_GETFLAGS, $flags) or die "FS_IOC_GETFLAGS failed - $!\n";
    $flags = pack('L!', (unpack('L!', $flags) & $mask) ^ $xor);
    ioctl($fh, FS_IOC_SETFLAGS, $flags) or die "FS_IOC_SETFLAGS failed - $!\n";
    return 1;
}

sub create_base {
    my ($class, $storeid, $scfg, $volname) = @_;

    my ($vtype, $name, $vmid, $basename, $basevmid, $isBase, $format) =
        $class->parse_volname($volname);

    my $newname = $name;
    $newname =~ s/^vm-/base-/;

    # If we're not working with a 'raw' file, which is the only thing that's "different" for btrfs,
    # or a subvolume, we forward to the DirPlugin
    if ($format ne 'raw' && $format ne 'subvol') {
        return PVE::Storage::Plugin::create_base(@_);
    }

    my $path = $class->filesystem_path($scfg, $volname);
    my $newvolname = $basename ? "$basevmid/$basename/$vmid/$newname" : "$vmid/$newname";
    my $newpath = $class->filesystem_path($scfg, $newvolname);

    my $subvol = $path;
    my $newsubvol = $newpath;
    if ($format eq 'raw') {
        $subvol = raw_file_to_subvol($subvol);
        $newsubvol = raw_file_to_subvol($newsubvol);
    }

    rename($subvol, $newsubvol)
        || die "rename '$subvol' to '$newsubvol' failed - $!\n";
    eval { $class->btrfs_cmd(['property', 'set', $newsubvol, 'ro', 'true']) };
    warn $@ if $@;

    return $newvolname;
}

sub clone_image {
    my ($class, $scfg, $storeid, $volname, $vmid, $snap) = @_;

    my ($vtype, $basename, $basevmid, undef, undef, $isBase, $format) =
        $class->parse_volname($volname);

    # If we're not working with a 'raw' file, which is the only thing that's "different" for btrfs,
    # or a subvolume, we forward to the DirPlugin
    if ($format ne 'raw' && $format ne 'subvol') {
        return PVE::Storage::DirPlugin::clone_image(@_);
    }

    my $imagedir = $class->get_subdir($scfg, 'images');
    $imagedir .= "/$vmid";
    mkpath $imagedir;

    my $path = $class->filesystem_path($scfg, $volname);
    my $newname = $class->find_free_diskname($storeid, $scfg, $vmid, $format, 1);

    # For btrfs subvolumes we don't actually need the "link":
    #my $newvolname = "$basevmid/$basename/$vmid/$newname";
    my $newvolname = "$vmid/$newname";
    my $newpath = $class->filesystem_path($scfg, $newvolname);

    my $subvol = $path;
    my $newsubvol = $newpath;
    if ($format eq 'raw') {
        $subvol = raw_file_to_subvol($subvol);
        $newsubvol = raw_file_to_subvol($newsubvol);
    }

    $class->btrfs_cmd(['subvolume', 'snapshot', '--', $subvol, $newsubvol]);

    return $newvolname;
}

sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size) = @_;

    if ($fmt ne 'raw' && $fmt ne 'subvol') {
        return $class->SUPER::alloc_image($storeid, $scfg, $vmid, $fmt, $name, $size);
    }

    # From Plugin.pm:

    my $imagedir = $class->get_subdir($scfg, 'images') . "/$vmid";

    mkpath $imagedir;

    $name = $class->find_free_diskname($storeid, $scfg, $vmid, $fmt, 1) if !$name;

    $name = $class->volname_for_format($name, $fmt, 0);

    # End copy from Plugin.pm

    my $subvol = "$imagedir/$name";
    # .raw is not part of the directory name
    $subvol =~ s/\.raw$//;

    die "disk image '$subvol' already exists\n" if -e $subvol;

    my $path;
    if ($fmt eq 'raw') {
        $path = "$subvol/disk.raw";
    }

    if ($fmt eq 'subvol' && !!$size) {
        # NOTE: `btrfs send/recv` actually drops quota information so supporting subvolumes with
        # quotas doesn't play nice with send/recv.
        die "btrfs quotas are currently not supported, use an unsized subvolume or a raw file\n";
    }

    $class->btrfs_cmd(['subvolume', 'create', '--', $subvol]);

    eval {
        if ($fmt eq 'subvol') {
            # Nothing to do for now...

            # This is how we *would* do it:
            # # Use the subvol's default 0/$id qgroup
            # eval {
            #     # This call should happen at storage creation instead and therefore governed by a
            #     # configuration option!
            #     # $class->btrfs_cmd(['quota', 'enable', $subvol]);
            #     my $id = $class->btrfs_get_subvol_id($subvol);
            #     $class->btrfs_cmd(['qgroup', 'limit', "${size}k", "0/$id", $subvol]);
            # };
        } elsif ($fmt eq 'raw') {
            sysopen my $fh, $path, O_WRONLY | O_CREAT | O_EXCL
                or die "failed to create raw file '$path' - $!\n";
            chattr($fh, ~FS_NOCOW_FL, FS_NOCOW_FL) if $scfg->{nocow};
            truncate($fh, $size * 1024)
                or die "failed to set file size for '$path' - $!\n";
            close($fh);
        } else {
            die "internal format error (format = $fmt)\n";
        }
    };

    if (my $err = $@) {
        eval { $class->btrfs_cmd(['subvolume', 'delete', '--', $subvol]); };
        warn $@ if $@;
        die $err;
    }

    return "$vmid/$name";
}

# Same as btrfsprogs does:
my sub path_is_subvolume : prototype($) {
    my ($path) = @_;
    my @stat = stat($path)
        or die "stat failed on '$path' - $!\n";
    my ($ino, $mode) = @stat[1, 2];
    return S_ISDIR($mode) && $ino == BTRFS_FIRST_FREE_OBJECTID;
}

# Not limited to 'disk-N' names, VM state volumes ('vm-ID-state-NAME') have snapshots too.
my $BTRFS_SNAPSHOT_REGEX = qr/((?:vm|base|subvol)-\d+-[^\@\/]+)(?:\@(\S+))$/;

# Calls `$code->($snap_name)` for each snapshot of the BTRFS subvolume.
my sub foreach_snapshot_of_subvol : prototype($$) {
    my ($subvol, $code) = @_;

    my $basename = basename($subvol);
    my $dir = dirname($subvol);
    dir_glob_foreach(
        $dir,
        $BTRFS_SNAPSHOT_REGEX,
        sub {
            my ($volume, $name, $snap_name) = ($1, $2, $3);
            return if !path_is_subvolume("$dir/$volume");
            return if $name ne $basename;
            $code->($snap_name);
        },
    );
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase, $_format) = @_;

    my ($vtype, undef, $vmid, undef, undef, undef, $format) = $class->parse_volname($volname);

    if (
        !defined($format)
        || !PVE::Storage::Common::is_guest_vtype($vtype)
        || ($format ne 'subvol' && $format ne 'raw')
    ) {
        return $class->SUPER::free_image($storeid, $scfg, $volname, $isBase, $_format);
    }

    my $path = $class->filesystem_path($scfg, $volname);

    my $subvol = $path;
    if ($format eq 'raw') {
        $subvol = raw_file_to_subvol($path);
    }

    my @snapshot_vols;
    foreach_snapshot_of_subvol(
        $subvol,
        sub {
            my ($snap_name) = @_;
            push @snapshot_vols, "$subvol\@$snap_name";
        },
    );

    $class->btrfs_cmd(['subvolume', 'delete', '--', @snapshot_vols, $subvol]);
    # try to cleanup directory to not clutter storage with empty $vmid dirs if
    # all images from a guest got deleted
    my $dir = dirname($subvol);
    rmdir($dir);

    return undef;
}

# Currently not used because quotas clash with send/recv.
# my sub btrfs_subvol_quota {
#     my ($class, $path) = @_;
#     my $id = '0/' . $class->btrfs_get_subvol_id($path);
#     my $search = qr/^\Q$id\E\s+(\d)+\s+\d+\s+(\d+)\s*$/;
#     my ($used, $size);
#     $class->btrfs_cmd(['qgroup', 'show', '--raw', '-rf', '--', $path], sub {
# 	return if defined($size);
# 	if ($_[0] =~ $search) {
# 	    ($used, $size) = ($1, $2);
# 	}
#     });
#     if (!defined($size)) {
# 	# syslog should include more information:
# 	syslog('err', "failed to get subvolume size for: $path (id $id)");
# 	# UI should only see the last path component:
# 	$path =~ s|^.*/||;
# 	die "failed to get subvolume size for $path\n";
#     }
#     return wantarray ? ($used, $size) : $size;
# }

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;

    my $path = $class->filesystem_path($scfg, $volname);

    my $format = ($class->parse_volname($volname))[6];

    if (defined($format) && $format eq 'subvol') {
        my $ctime = (stat($path))[10];
        my ($used, $size) = (0, 0);
        #my ($used, $size) = btrfs_subvol_quota($class, $path); # uses wantarray
        return wantarray ? ($size, 'subvol', $used, undef, $ctime) : $size;
    }

    return PVE::Storage::Plugin::file_size_info($path, $timeout, $format);
}

sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running, $snapname) = @_;

    my $format = ($class->parse_volname($volname))[6];
    if ($format eq 'subvol') {
        die "resizing a snapshot is not supported for format 'subvol' in $class\n" if $snapname;
        # NOTE: `btrfs send/recv` actually drops quota information so supporting subvolumes with
        # quotas doesn't play nice with send/recv.
        die "cannot resize subvolume - btrfs quotas are currently not supported\n";
        # my $path = $class->filesystem_path($scfg, $volname);
        # my $id = '0/' . $class->btrfs_get_subvol_id($path);
        # $class->btrfs_cmd(['qgroup', 'limit', '--', "${size}k", "0/$id", $path]);
        # return undef;
    }

    return PVE::Storage::Plugin::volume_resize(@_);
}

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    my ($name, $vmid, $format) = ($class->parse_volname($volname))[1, 2, 6];
    if ($format ne 'subvol' && $format ne 'raw') {
        return PVE::Storage::Plugin::volume_snapshot(@_);
    }

    my $path = $class->filesystem_path($scfg, $volname);
    my $snap_path = $class->filesystem_path($scfg, $volname, $snap);

    if ($format eq 'raw') {
        $path = raw_file_to_subvol($path);
        $snap_path = raw_file_to_subvol($snap_path);
    }

    $class->btrfs_cmd(['subvolume', 'snapshot', '-r', '--', $path, $snap_path]);
    return undef;
}

sub volume_rollback_is_possible {
    my ($class, $scfg, $storeid, $volname, $snap, $blockers) = @_;

    return 1;
}

sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    my ($name, $format) = ($class->parse_volname($volname))[1, 6];

    if ($format ne 'subvol' && $format ne 'raw') {
        return PVE::Storage::Plugin::volume_snapshot_rollback(@_);
    }

    my $path = $class->filesystem_path($scfg, $volname);
    my $snap_path = $class->filesystem_path($scfg, $volname, $snap);

    if ($format eq 'raw') {
        $path = raw_file_to_subvol($path);
        $snap_path = raw_file_to_subvol($snap_path);
    }

    # Simple version would be:
    #   rename old to temp
    #   create new
    #   on error rename temp back
    # But for atomicity in case the rename after create-failure *also* fails, we create the new
    # subvol first, then use RENAME_EXCHANGE,
    my $tmp_path = "$path.tmp.$$";
    $class->btrfs_cmd(['subvolume', 'snapshot', '--', $snap_path, $tmp_path]);
    # The paths are absolute, so pass -1 as file descriptors.
    my $ok = PVE::Tools::renameat2(-1, $tmp_path, -1, $path, &PVE::Tools::RENAME_EXCHANGE);

    eval { $class->btrfs_cmd(['subvolume', 'delete', '--', $tmp_path]) };
    warn "failed to remove '$tmp_path' subvolume: $@" if $@;

    if (!$ok) {
        die "failed to rotate '$tmp_path' into place at '$path' - $!\n";
    }

    return undef;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;

    my ($name, $vmid, $format) = ($class->parse_volname($volname))[1, 2, 6];

    if ($format ne 'subvol' && $format ne 'raw') {
        return PVE::Storage::Plugin::volume_snapshot_delete(@_);
    }

    my $path = $class->filesystem_path($scfg, $volname, $snap);

    if ($format eq 'raw') {
        $path = raw_file_to_subvol($path);
    }

    $class->btrfs_cmd(['subvolume', 'delete', '--', $path]);

    return undef;
}

sub storage_can_replicate {
    my ($class, $scfg, $storeid, $format) = @_;

    return 1 if $format eq 'raw' || $format eq 'subvol';

    return 0;
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running) = @_;

    my $features = {
        snapshot => {
            current => { qcow2 => 1, raw => 1, subvol => 1 },
            snap => { qcow2 => 1, raw => 1, subvol => 1 },
        },
        clone => {
            base => { qcow2 => 1, raw => 1, subvol => 1, vmdk => 1 },
            current => { raw => 1 },
            snap => { raw => 1 },
        },
        template => {
            current => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
        },
        copy => {
            base => { qcow2 => 1, raw => 1, subvol => 1, vmdk => 1 },
            current => { qcow2 => 1, raw => 1, subvol => 1, vmdk => 1 },
            snap => { qcow2 => 1, raw => 1, subvol => 1 },
        },
        sparseinit => {
            base => { qcow2 => 1, raw => 1, vmdk => 1 },
            current => { qcow2 => 1, raw => 1, vmdk => 1 },
        },
        replicate => {
            base => { raw => 1, subvol => 1 },
            current => { raw => 1, subvol => 1 },
        },
        rename => {
            current => { qcow2 => 1, raw => 1, vmdk => 1 },
        },
    };

    my ($vtype, $name, $vmid, $basename, $basevmid, $isBase, $format) =
        $class->parse_volname($volname);

    my $key = undef;
    if ($snapname) {
        $key = 'snap';
    } else {
        $key = $isBase ? 'base' : 'current';
    }

    return 1 if defined($features->{$feature}->{$key}->{$format});

    return undef;
}

my sub btrfs_subvolume_info($) {
    my ($path) = @_;

    my $output = '';
    {
        local $ENV{LC_ALL} = 'C';
        run_command(
            ['btrfs', 'subvolume', 'show', '--', $path],
            outfunc => sub { $output .= $_[0] . "\n" },
        );
    }

    my ($uuid) = $output =~ /^[ \t]*UUID:\s*(\S+)\s*$/m;
    my ($received_uuid) = $output =~ /^[ \t]*Received UUID:\s*(\S+)\s*$/m;
    my ($subvolume_id) = $output =~ /^[ \t]*Subvolume ID:\s*(\d+)\s*$/m;
    my ($date, $time, $tz_sign, $tz_hours, $tz_minutes) =
        $output =~ /^[ \t]*Creation time:\s*(\S+)\s+(\S+)\s+([+-])(\d{2}):?(\d{2})\s*$/m;

    die "failed to parse btrfs subvolume info for '$path'\n"
        if !defined($uuid) || !defined($received_uuid) || !defined($subvolume_id)
        || !defined($date) || !defined($time)
        || !defined($tz_sign) || !defined($tz_hours) || !defined($tz_minutes);

    my ($year, $month, $day) = $date =~ /^(\d{4})-(\d{2})-(\d{2})$/;
    my ($hour, $minute, $second) = $time =~ /^(\d{2}):(\d{2}):(\d{2})$/;
    die "failed to parse btrfs subvolume creation time for '$path'\n"
        if !defined($year) || !defined($month) || !defined($day)
        || !defined($hour) || !defined($minute) || !defined($second);

    my $timestamp = timegm($second, $minute, $hour, $day, $month - 1, $year);
    my $timezone_offset = ($tz_hours * 60 + $tz_minutes) * 60;
    $timestamp -= ($tz_sign eq '+' ? $timezone_offset : -$timezone_offset);

    return {
        id => $received_uuid eq '-' ? $uuid : $received_uuid,
        subvolume_id => $subvolume_id,
        timestamp => $timestamp,
    };
}

sub volume_snapshot_info {
    my ($class, $scfg, $storeid, $volname) = @_;

    my $format = ($class->parse_volname($volname))[6];
    return PVE::Storage::Plugin::volume_snapshot_info(@_)
        if $format ne 'raw' && $format ne 'subvol';

    my $path = $class->filesystem_path($scfg, $volname);
    $path = raw_file_to_subvol($path) if $format eq 'raw';
    return {} if !-e $path;

    my $info = {};
    foreach_snapshot_of_subvol(
        $path,
        sub {
            my ($snap_name) = @_;
            $info->{$snap_name} = btrfs_subvolume_info("$path\@$snap_name");
        },
    );

    return $info;
}

sub list_images {
    my ($class, $storeid, $scfg, $vmid, $vollist, $cache) = @_;
    my $imagedir = $class->get_subdir($scfg, 'images');

    my $res = [];

    # Copied from Plugin.pm, with file_size_info calls adapted:
    foreach my $fn (<$imagedir/[0-9][0-9]*/*>) {
        # different to in Plugin.pm the regex below also excludes '@' as valid file name
        next if $fn !~ m@^(/.+/(\d+)/([^/\@.]+(?:\.(qcow2|vmdk|subvol))?))$@;
        $fn = $1; # untaint

        my $owner = $2;
        my $name = $3;
        my $ext = $4;

        next if !$vollist && defined($vmid) && ($owner ne $vmid);

        my $volid = "$storeid:$owner/$name";
        my ($size, $format, $used, $parent, $ctime);

        if (!$ext) { # raw
            $volid .= '.raw';
            $format = 'raw';
            ($size, undef, $used, $parent, $ctime) =
                PVE::Storage::Plugin::file_size_info("$fn/disk.raw", undef, $format);
        } elsif ($ext eq 'subvol') {
            ($used, $size) = (0, 0);
            #($used, $size) = btrfs_subvol_quota($class, $fn);
            $format = 'subvol';
        } else {
            $format = $ext;
            ($size, undef, $used, $parent, $ctime) =
                eval { PVE::Storage::Plugin::file_size_info($fn, undef, $format); };
            if (my $err = $@) {
                die $err if $err !~ m/Image is not in \S+ format$/;
                warn "image '$fn' is not in expected format '$format', querying as raw\n";
                ($size, undef, $used, $parent, $ctime) =
                    PVE::Storage::Plugin::file_size_info($fn, undef, 'raw');
                $format = 'invalid';
            }
        }
        next if !defined($size);

        if ($vollist) {
            next if !grep { $_ eq $volid } @$vollist;
        }

        my $info = {
            volid => $volid,
            format => $format,
            size => $size,
            vmid => $owner,
            used => $used,
            parent => $parent,
        };

        $info->{ctime} = $ctime if $ctime;

        push @$res, $info;
    }

    return $res;
}

sub volume_export_formats {
    my ($class, $scfg, $storeid, $volname, $snapshot, $base_snapshot, $with_snapshots) = @_;

    # We can do whatever `DirPlugin` can do.
    my @result = PVE::Storage::Plugin::volume_export_formats(@_);

    # `btrfs send` only works on snapshots:
    return @result if !defined $snapshot;

    # Finally, `btrfs send` only works on formats where we actually use btrfs subvolumes:
    my $format = ($class->parse_volname($volname))[6];
    return @result if $format ne 'raw' && $format ne 'subvol';

    return ('btrfs', @result);
}

sub volume_import_formats {
    my ($class, $scfg, $storeid, $volname, $snapshot, $base_snapshot, $with_snapshots) = @_;

    # Same as export-formats, beware the parameter order:
    return volume_export_formats(
        $class, $scfg, $storeid, $volname, $snapshot, $base_snapshot, $with_snapshots,
    );
}

sub volume_export {
    my (
        $class,
        $scfg,
        $storeid,
        $fh,
        $volname,
        $format,
        $snapshot,
        $base_snapshot,
        $with_snapshots,
    ) = @_;

    if ($format ne 'btrfs') {
        return PVE::Storage::Plugin::volume_export(@_);
    }

    die "format 'btrfs' only works on snapshots\n"
        if !defined $snapshot;

    my $volume_format = ($class->parse_volname($volname))[6];

    die "btrfs-sending volumes of type $volume_format ('$volname') is not supported\n"
        if $volume_format ne 'raw' && $volume_format ne 'subvol';

    my $path = $class->path($scfg, $volname, $storeid);

    if ($volume_format eq 'raw') {
        $path = raw_file_to_subvol($path);
    }

    # Protocol v2 punches incremental holes instead of writing zero-filled ranges.
    my $cmd = ['btrfs', '-q', 'send', '-e', '--proto', '2'];
    if (defined($base_snapshot)) {
        my $base = $class->path($scfg, $volname, $storeid, $base_snapshot);
        if ($volume_format eq 'raw') {
            $base = raw_file_to_subvol($base);
        }
        push @$cmd, '-p', $base;
    }
    push @$cmd, '--';
    if (ref($with_snapshots) eq 'ARRAY') {
        push @$cmd, (map { "$path\@$_" } ($with_snapshots // [])->@*);
    } elsif ($with_snapshots) {
        my $snapshots = $class->volume_snapshot_info($scfg, $storeid, $volname);
        my $base_subvolume_id;
        if (defined($base_snapshot)) {
            my $base_info = $snapshots->{$base_snapshot};
            die "base snapshot '$base_snapshot' not found for '$volname'\n" if !$base_info;
            die "base snapshot '$base_snapshot' has no subvolume ID\n"
                if !defined($base_info->{subvolume_id});
            $base_subvolume_id = $base_info->{subvolume_id};
        }

        # Subvolume IDs retain creation order even when snapshot timestamps share a second.
        for my $snap_name (
            sort {
                $snapshots->{$a}->{subvolume_id} <=> $snapshots->{$b}->{subvolume_id}
                    || $a cmp $b
            } keys $snapshots->%*
        ) {
            next if defined($snapshot) && $snap_name eq $snapshot;
            next if defined($base_subvolume_id)
                && $snapshots->{$snap_name}->{subvolume_id} <= $base_subvolume_id;
            push @$cmd, "$path\@$snap_name";
        }
    }
    $path .= "\@$snapshot" if defined($snapshot);
    push @$cmd, $path;

    run_command($cmd, output => '>&' . fileno($fh));
    return;
}

sub volume_import {
    my (
        $class,
        $scfg,
        $storeid,
        $fh,
        $volname,
        $format,
        $snapshot,
        $base_snapshot,
        $with_snapshots,
        $allow_rename,
        $source_snapshots,
    ) = @_;

    if ($format ne 'btrfs') {
        return PVE::Storage::Plugin::volume_import(@_);
    }

    die "format 'btrfs' only works on snapshots\n"
        if !defined $snapshot;

    my ($vtype, $name, $vmid, $basename, $basevmid, $isBase, $volume_format) =
        $class->parse_volname($volname);

    die "btrfs-receiving volumes of type $volume_format ('$volname') is not supported\n"
        if $volume_format ne 'raw' && $volume_format ne 'subvol';

    my $source_snapshot_set;
    if (defined($source_snapshots)) {
        die "invalid source snapshot inventory\n" if ref($source_snapshots) ne 'ARRAY';
        $source_snapshot_set = { map { $_ => 1 } @$source_snapshots };
        die "source snapshot inventory does not contain current snapshot '$snapshot'\n"
            if !$source_snapshot_set->{$snapshot};
        die "source snapshot inventory does not contain base snapshot '$base_snapshot'\n"
            if defined($base_snapshot) && !$source_snapshot_set->{$base_snapshot};
    }

    if (defined($base_snapshot)) {
        my $path = $class->path($scfg, $volname, $storeid, $base_snapshot);
        $path = raw_file_to_subvol($path) if $volume_format eq 'raw';
        die "base snapshot '$base_snapshot' not found - no such directory '$path'\n"
            if !path_is_subvolume($path);
    }

    my $destination = $class->filesystem_path($scfg, $volname);
    if ($volume_format eq 'raw') {
        $destination = raw_file_to_subvol($destination);
    }

    if (!defined($base_snapshot) && -e $destination) {
        die "volume $volname already exists\n" if !$allow_rename;
        my $newname = $class->find_free_diskname($storeid, $scfg, $vmid, $volume_format, 1);
        $volname = "$vmid/$newname";
        $destination = $class->filesystem_path($scfg, $volname);
        $destination = raw_file_to_subvol($destination) if $volume_format eq 'raw';
    }

    my $imagedir = $class->get_subdir($scfg, $vtype);
    $imagedir .= "/$vmid" if PVE::Storage::Common::is_guest_vtype($vtype);
    mkdir($imagedir); # FIXME: if $scfg->{mkdir};

    my $diskname = basename($destination);
    my $read_snapshot_entries = sub {
        my $entries = {};
        my $dir = IO::Dir->new($imagedir)
            or die "failed to open image directory '$imagedir' - $!\n";
        while (defined(my $entry = $dir->read)) {
            next if $entry eq '.' || $entry eq '..';
            next if $entry !~ /^$BTRFS_SNAPSHOT_REGEX$/;
            my ($cur_diskname, $cur_snapshot) = ($1, $2);
            $entries->{$entry} = {
                diskname => $cur_diskname,
                snapshot => $cur_snapshot,
            };
        }
        $dir->close;
        return $entries;
    };
    my $existing_snapshots = $read_snapshot_entries->();
    die "full receive for '$volname' found existing snapshots; remove the stale target "
        . "snapshots before retrying\n"
        if !defined($base_snapshot)
        && grep { $existing_snapshots->{$_}->{diskname} eq $diskname }
        keys $existing_snapshots->%*;

    my $tmppath = "$imagedir/recv.$vmid.tmp";
    if (!mkdir($tmppath)) {
        die "temp receive directory already exists at '$tmppath', incomplete concurrent import?\n"
            if $! == EEXIST;
        die "failed to create temporary receive directory at '$tmppath' - $!\n";
    }

    my $dh = IO::Dir->new($tmppath)
        or die "failed to open temporary receive directory '$tmppath' - $!\n";
    eval {
        # Receive at the final parent so read-only received snapshots do not need to be moved.
        run_command(
            ['btrfs', '-q', 'receive', '-e', '--', $imagedir],
            input => '<&' . fileno($fh),
        );

        my $received_entries = $read_snapshot_entries->();
        my @new_entries = grep { !$existing_snapshots->{$_} } keys $received_entries->%*;
        my $stream_diskname;
        for my $entry (@new_entries) {
            my $received_diskname = $received_entries->{$entry}->{diskname};
            if (defined($stream_diskname)) {
                die "multiple disks contained in stream ('$stream_diskname' vs '$received_diskname')\n"
                    if $stream_diskname ne $received_diskname;
            } else {
                $stream_diskname = $received_diskname;
            }
        }
        die "received disk name '$stream_diskname' does not match target '$diskname'\n"
            if defined($stream_diskname) && $stream_diskname ne $diskname;
        die "send stream did not contain the expected current snapshot '$snapshot'\n"
            if !grep {
                $received_entries->{$_}->{diskname} eq $diskname
                    && $received_entries->{$_}->{snapshot} eq $snapshot
            } @new_entries;
        my $new_current = "$tmppath/current";
        $class->btrfs_cmd([
            'subvolume', 'snapshot', '--', "$destination\@$snapshot", $new_current,
        ]);
        if (defined($base_snapshot)) {
            PVE::Tools::renameat2(
                -1,
                $new_current,
                -1,
                $destination,
                &PVE::Tools::RENAME_EXCHANGE,
            ) or die "failed to rotate received volume '$new_current' into place at '$destination'"
                . " - $!\n";
        } else {
            PVE::Tools::renameat2(
                -1,
                $new_current,
                -1,
                $destination,
                &PVE::Tools::RENAME_NOREPLACE,
            ) or die "failed to move received volume '$new_current' into place at '$destination'"
                . " - $!\n";
        }
    };
    my $err = $@;

    eval {
        # The temporary directory may contain the previous current volume after an exchange.
        if ($dh) {
            $dh->rewind;
            while (defined(my $entry = $dh->read)) {
                next if $entry eq '.' || $entry eq '..';
                eval { $class->btrfs_cmd(['subvolume', 'delete', '--', "$tmppath/$entry"]) };
                warn $@ if $@;
            }
            $dh->close;
            undef $dh;
        }
        if (!rmdir($tmppath)) {
            warn "failed to remove temporary directory '$tmppath' - $!\n";
        }
    };
    warn $@ if $@;
    if ($err) {
        my $received_entries = eval { $read_snapshot_entries->() };
        if (my $cleanup_err = $@) {
            warn $cleanup_err;
        } elsif ($received_entries) {
            for my $entry (keys $received_entries->%*) {
                next if $existing_snapshots->{$entry};
                eval {
                    $class->btrfs_cmd(['subvolume', 'delete', '--', "$imagedir/$entry"]);
                };
                warn $@ if $@;
            }
        }
        # clean up if the directory ended up being empty after an error
        rmdir($tmppath);
        die $err;
    }

    if (defined($source_snapshot_set)) {
        my $entries = $read_snapshot_entries->();
        for my $entry (keys $entries->%*) {
            my $info = $entries->{$entry};
            next if $info->{diskname} ne $diskname;
            next if $source_snapshot_set->{ $info->{snapshot} };

            eval {
                $class->btrfs_cmd(['subvolume', 'delete', '--', "$imagedir/$entry"]);
            };
            warn "failed to delete target-only snapshot '$info->{snapshot}' on '$volname' - $@\n"
                if $@;
        }
    }

    return "$storeid:$volname";
}

sub rename_volume {
    my ($class, $scfg, $storeid, $source_volname, $target_vmid, $target_volname) = @_;
    die "no path found\n" if !$scfg->{path};

    my $format = ($class->parse_volname($source_volname))[6];

    if ($format ne 'raw' && $format ne 'subvol') {
        return $class->SUPER::rename_volume(
            $scfg, $storeid, $source_volname, $target_vmid, $target_volname,
        );
    }

    $target_volname = $class->find_free_diskname($storeid, $scfg, $target_vmid, $format, 1)
        if !$target_volname;
    $target_volname = $class->volname_for_format($target_volname, $format, 0);
    $target_volname = "$target_vmid/$target_volname";

    my $basedir = $class->get_subdir($scfg, 'images');

    mkpath "${basedir}/${target_vmid}";
    my $source_dir = raw_name_to_dir($source_volname);
    my $target_dir = raw_name_to_dir($target_volname);

    my $old_path = "${basedir}/${source_dir}";
    my $new_path = "${basedir}/${target_dir}";

    die "target volume '${target_volname}' already exists\n" if -e $new_path;
    rename $old_path, $new_path
        || die "rename '$old_path' to '$new_path' failed - $!\n";

    return "${storeid}:$target_volname";
}

sub rename_snapshot {
    my ($class, $scfg, $storeid, $volname, $source_snap, $target_snap) = @_;

    die "rename_snapshot is not supported for $class";
}

sub get_import_metadata {
    return PVE::Storage::DirPlugin::get_import_metadata(@_);
}

1
