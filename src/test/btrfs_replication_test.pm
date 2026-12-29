use v5.36;

use lib '..';

use File::Temp qw(tempdir);
use IO::File;
use Test::MockModule;
use Test::More;

use PVE::Storage::BTRFSPlugin;

my $class = 'PVE::Storage::BTRFSPlugin';

ok($class->storage_can_replicate({}, 'btrfs', 'raw'), 'raw volumes can be replicated');
ok($class->storage_can_replicate({}, 'btrfs', 'subvol'), 'subvolumes can be replicated');
ok(!$class->storage_can_replicate({}, 'btrfs', 'qcow2'), 'qcow2 volumes cannot be replicated');

ok(
    $class->volume_has_feature({}, 'replicate', 'btrfs', '100/vm-100-disk-0.raw', undef, 0),
    'current raw volumes support replication',
);
ok(
    $class->volume_has_feature({}, 'replicate', 'btrfs', '100/base-100-disk-0.subvol', undef, 0),
    'base subvolumes support replication',
);
ok(
    !$class->volume_has_feature({}, 'replicate', 'btrfs', '100/vm-100-disk-0.qcow2', undef, 0),
    'qcow2 volumes do not advertise replication',
);

is_deeply(
    [$class->volume_export_formats(
        { path => '/mnt' }, 'btrfs', '100/vm-100-disk-0.raw', 'sync-new', undef, 0,
    )],
    ['btrfs'],
    'btrfs send is offered for snapshots',
);
is_deeply(
    [$class->volume_export_formats(
        { path => '/mnt' }, 'btrfs', '100/vm-100-disk-0.raw', 'sync-new', 'sync-old', 1,
    )],
    ['btrfs'],
    'btrfs send is offered for incremental replication with snapshots',
);

my @commands;
my $plugin = Test::MockModule->new($class);
$plugin->mock(run_command => sub { push @commands, $_[0]; });

my $fh = IO::File->new_tmpfile() or die "failed to create temporary stream\n";
$plugin->mock(
    volume_snapshot_info => sub {
        return {
            '__replicate_101-0_1000__' => { subvolume_id => 9 },
            '__replicate_101-1_1100__' => { subvolume_id => 10 },
            'guest-snapshot' => { subvolume_id => 11 },
            '__replicate_101-0_1200__' => { subvolume_id => 12 },
            '__replicate_101-1_1300__' => { subvolume_id => 13 },
            '__replicate_101-0_1400__' => { subvolume_id => 14 },
        };
    },
);
$class->volume_export(
    { path => '/mnt' },
    'btrfs',
    $fh,
    '100/vm-100-disk-0.raw',
    'btrfs',
    '__replicate_101-0_1400__',
    '__replicate_101-0_1000__',
    1,
);

is_deeply(
    $commands[0],
    [
        'btrfs',
        '-q',
        'send',
        '-e',
        '--proto',
        '2',
        '-p',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-0_1000__',
        '--',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-1_1100__',
        '/mnt/images/100/vm-100-disk-0@guest-snapshot',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-0_1200__',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-1_1300__',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-0_1400__',
    ],
    'incremental send includes snapshots from all replication jobs',
);

$plugin->mock(
    volume_snapshot_info => sub {
        return {
            '__replicate_101-0_1000__' => { subvolume_id => 9 },
            '__replicate_101-1_1100__' => { subvolume_id => 10 },
            'guest-snapshot' => { subvolume_id => 11 },
            '__replicate_101-0_1200__' => { subvolume_id => 12 },
            '__replicate_101-1_1300__' => { subvolume_id => 13 },
            '__replicate_101-0_1400__' => { subvolume_id => 14 },
            '__migration__' => { subvolume_id => 15 },
        };
    },
);
$class->volume_export(
    { path => '/mnt' },
    'btrfs',
    $fh,
    '100/vm-100-disk-0.raw',
    'btrfs',
    '__migration__',
    undef,
    1,
);
is_deeply(
    $commands[1],
    [
        'btrfs',
        '-q',
        'send',
        '-e',
        '--proto',
        '2',
        '--',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-0_1000__',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-1_1100__',
        '/mnt/images/100/vm-100-disk-0@guest-snapshot',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-0_1200__',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-1_1300__',
        '/mnt/images/100/vm-100-disk-0@__replicate_101-0_1400__',
        '/mnt/images/100/vm-100-disk-0@__migration__',
    ],
    'migration export includes the replication snapshots needed on the new node',
);

$class->volume_export(
    { path => '/mnt' },
    'btrfs',
    $fh,
    '100/vm-100-disk-0.raw',
    'btrfs',
    '__migration__',
    undef,
    0,
);
is_deeply(
    $commands[2],
    [
        'btrfs',
        '-q',
        'send',
        '-e',
        '--proto',
        '2',
        '--',
        '/mnt/images/100/vm-100-disk-0@__migration__',
    ],
    'migration snapshot is sent using protocol 2 without replication snapshots',
);

my $tempdir = tempdir(CLEANUP => 1);
my $images_dir = "$tempdir/images";
mkdir($images_dir) or die "failed to create image directory: $!\n";
$plugin->mock(filesystem_path => sub { return "$images_dir/100/vm-100-disk-0/disk.raw"; });
$plugin->mock(get_subdir => sub { return $images_dir; });
my $image_vmid_dir = "$images_dir/100";
mkdir($image_vmid_dir) or die "failed to create image VM directory: $!\n";
for my $snapname ('__replicate_101-0_1000__', '__replicate_101-1_1100__', 'target-only-snapshot') {
    mkdir("$image_vmid_dir/vm-100-disk-0\@$snapname")
        or die "failed to create existing snapshot fixture: $!\n";
}
my @btrfs_commands;
$plugin->mock(btrfs_cmd => sub { push @btrfs_commands, $_[1]; });
$plugin->mock(path_is_subvolume => sub { return 1; });
my $receive_command;
$plugin->mock(
    run_command => sub {
        my ($command) = @_;
        $receive_command = $command;
        for my $snapname (
            '__replicate_101-1_1200__',
            'guest-snapshot',
            '__replicate_101-0_1400__',
        ) {
            mkdir("$image_vmid_dir/vm-100-disk-0\@$snapname")
                or die "failed to create received snapshot fixture: $!\n";
        }
    },
);
my $tools = Test::MockModule->new('PVE::Tools');
$tools->mock(renameat2 => sub { return 1; });

$class->volume_import(
    { path => $images_dir },
    'btrfs',
    $fh,
    '100/vm-100-disk-0.raw',
    'btrfs',
    '__replicate_101-0_1400__',
    '__replicate_101-0_1000__',
    1,
    0,
    [
        '__replicate_101-0_1000__',
        '__replicate_101-1_1200__',
        'guest-snapshot',
        '__replicate_101-0_1400__',
    ],
);
is(
    $receive_command->[-1],
    $image_vmid_dir,
    'received read-only snapshots are written directly to their final parent',
);
my @deleted_snapshots =
    map { $_->[-1] } grep { $_->[0] eq 'subvolume' && $_->[1] eq 'delete' } @btrfs_commands;
is_deeply(
    [sort @deleted_snapshots],
    [
        "$image_vmid_dir/vm-100-disk-0\@__replicate_101-1_1100__",
        "$image_vmid_dir/vm-100-disk-0\@target-only-snapshot",
    ],
    'cleanup deletes target snapshots missing from the source inventory',
);

my $state_snapshot = "$image_vmid_dir/vm-100-state-pre-upgrade\@__replicate_101-0_1400__";
$plugin->mock(filesystem_path => sub { return "$images_dir/100/vm-100-state-pre-upgrade/disk.raw" });
$plugin->mock(
    run_command => sub {
        mkdir($state_snapshot) or die "failed to create received snapshot fixture: $!\n";
    },
);
eval {
    $class->volume_import(
        { path => $images_dir },
        'btrfs',
        $fh,
        '100/vm-100-state-pre-upgrade.raw',
        'btrfs',
        '__replicate_101-0_1400__',
        undef,
        0,
        0,
        ['__replicate_101-0_1400__'],
    );
};
is($@, '', 'snapshots of VM state volumes are recognized');

done_testing();
