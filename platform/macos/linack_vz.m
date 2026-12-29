// SPDX-License-Identifier: Apache-2.0
// Apple's Virtualization framework for src/vm.cl: one Linux microVM per process, on a dispatch queue of its own.
#import <Foundation/Foundation.h>
#import <Virtualization/Virtualization.h>
#include "linack_platform.h"

#if !__has_feature(objc_arc)
#error "build this file with -fobjc-arc"
#endif

// Connections that the guest opens, in the order in which they came.
@interface LinackDoor : NSObject <VZVirtioSocketListenerDelegate>
@end
static NSMutableArray<NSNumber *> *waiting;
static dispatch_semaphore_t arrived;
static volatile int vm_stopped;
@implementation LinackDoor
- (BOOL)listener:(VZVirtioSocketListener *)l shouldAcceptNewConnection:(VZVirtioSocketConnection *)x fromSocketDevice:(VZVirtioSocketDevice *)d {
    (void)l; (void)d;
    int fd = fcntl(x.fileDescriptor, F_DUPFD_CLOEXEC, 3); if (fd < 0) return NO;
    @synchronized(waiting) {
        if (vm_stopped) { close(fd); return NO; }
        [waiting addObject:@(fd)];
    }
    dispatch_semaphore_signal(arrived);
    return YES;
}
@end
static LinackDoor *door;
static VZVirtioSocketListener *listener;

static VZVirtualMachine *vm;
static dispatch_queue_t queue;
static NSMutableDictionary<NSString *, VZSharedDirectory *> *vol_dirs;

static ClackString text(NSString *s) { return clack_str_from_cstr(s.UTF8String ?: ""); }
static ClackString problem(NSString *what, NSError *e) {
    NSString *why = e.localizedFailureReason ?: e.localizedDescription ?: @"unknown error";
    return text([NSString stringWithFormat:@"%@: %@", what, why]);
}
static NSURL *file(NSString *path) { return [NSURL fileURLWithPath:path]; }

ClackString lk_vm_info(void) {
    @autoreleasepool {
        const char *r = "notSupported";
#if defined(__arm64__)
        switch (VZLinuxRosettaDirectoryShare.availability) {
        case VZLinuxRosettaAvailabilityInstalled: r = "installed"; break;
        case VZLinuxRosettaAvailabilityNotInstalled: r = "notInstalled"; break;
        default: break;
        }
#endif
        return clack_str_fmt("{\"supported\":%s,\"rosetta\":\"%s\",\"cpus\":%d}", VZVirtualMachine.isSupported ? "true" : "false", r, (int)NSProcessInfo.processInfo.processorCount);
    }
}

static VZDirectoryShare *share_of(NSString *path, BOOL ro) {
    return [[VZSingleDirectoryShare alloc] initWithDirectory:[[VZSharedDirectory alloc] initWithURL:file(path) readOnly:ro]];
}
static VZVirtioFileSystemDeviceConfiguration *fs(NSString *tag, VZDirectoryShare *share) {
    VZVirtioFileSystemDeviceConfiguration *f = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:tag];
    f.share = share; return f;
}

ClackString lk_vm_start(ClackString config) {
    @autoreleasepool {
        NSError *e = nil;
        NSDictionary *o = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:config.data length:config.len] options:0 error:&e];
        if (!o) return problem(@"bad microVM settings", e);
        VZVirtualMachineConfiguration *c = [[VZVirtualMachineConfiguration alloc] init];
        VZLinuxBootLoader *boot = [[VZLinuxBootLoader alloc] initWithKernelURL:file(o[@"kernel"])];
        boot.initialRamdiskURL = file(o[@"initrd"]); boot.commandLine = o[@"cmdline"]; c.bootLoader = boot;
        c.platform = [[VZGenericPlatformConfiguration alloc] init];
        c.CPUCount = MIN(MAX([o[@"cpus"] unsignedIntegerValue], VZVirtualMachineConfiguration.minimumAllowedCPUCount), VZVirtualMachineConfiguration.maximumAllowedCPUCount);
        c.memorySize = MIN(MAX([o[@"memory"] unsignedLongLongValue] << 20, VZVirtualMachineConfiguration.minimumAllowedMemorySize), VZVirtualMachineConfiguration.maximumAllowedMemorySize);
        c.entropyDevices = @[ [[VZVirtioEntropyDeviceConfiguration alloc] init] ];
        c.memoryBalloonDevices = @[ [[VZVirtioTraditionalMemoryBalloonDeviceConfiguration alloc] init] ];
        c.socketDevices = @[ [[VZVirtioSocketDeviceConfiguration alloc] init] ];

        int log = open([o[@"console"] fileSystemRepresentation], O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (log < 0) return clack_str_fmt("cannot write the console log: %s", strerror(errno));
        VZVirtioConsoleDeviceSerialPortConfiguration *port = [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
        port.attachment = [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:nil fileHandleForWriting:[[NSFileHandle alloc] initWithFileDescriptor:log closeOnDealloc:YES]];
        c.serialPorts = @[ port ];

        NSMutableArray *disks = [NSMutableArray new];
        VZDiskImageStorageDeviceAttachment *d = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:file(o[@"modules"]) readOnly:YES error:&e];
        if (!d) return problem(@"cannot attach the kernel modules", e);
        [disks addObject:[[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:d]];
        // Room for what containers write beyond the memory. The file is sparse and nothing in it outlives the microVM.
        d = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:file(o[@"swap"]) readOnly:NO cachingMode:VZDiskImageCachingModeCached synchronizationMode:VZDiskImageSynchronizationModeNone error:&e];
        if (!d) return problem(@"cannot attach the scratch disk", e);
        [disks addObject:[[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:d]];
        if ([o[@"vols"] boolValue]) {
            d = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:file(o[@"persistent"]) readOnly:NO error:&e];
            if (!d) return problem(@"cannot attach the profile disk", e);
            [disks addObject:[[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:d]];
            if ([o[@"migrate_src"] isKindOfClass:[NSString class]] && [o[@"migrate_src"] length] > 0) {
                d = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:file(o[@"migrate_src"]) readOnly:YES error:&e];
                if (!d) return problem(@"cannot attach old profile disk for migration", e);
                [disks addObject:[[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:d]];
            }
        }
        c.storageDevices = disks;

        if ([o[@"net"] boolValue]) {
            VZVirtioNetworkDeviceConfiguration *n = [[VZVirtioNetworkDeviceConfiguration alloc] init];
            n.attachment = [[VZNATNetworkDeviceAttachment alloc] init]; n.MACAddress = VZMACAddress.randomLocallyAdministeredAddress;
            c.networkDevices = @[ n ];
        }
        NSMutableArray *dirs = [NSMutableArray arrayWithObject:fs(@"store", share_of(o[@"store"], YES))];
#if defined(__arm64__)
        if ([o[@"rosetta"] boolValue]) {
            VZLinuxRosettaDirectoryShare *r = [[VZLinuxRosettaDirectoryShare alloc] initWithError:&e];
            if (!r) return problem(@"cannot use Rosetta", e);
            [dirs addObject:fs(@"rosetta", r)];
        }
#endif
        vol_dirs = [NSMutableDictionary new];
        for (NSDictionary *v in o[@"volumes"]) {
            vol_dirs[v[@"tag"]] = [[VZSharedDirectory alloc] initWithURL:file(v[@"path"]) readOnly:[v[@"ro"] boolValue]];
        }
        if ([o[@"vols"] boolValue] || vol_dirs.count > 0) {
            [dirs addObject:fs(@"vols", [[VZMultipleDirectoryShare alloc] initWithDirectories:vol_dirs])];
        }
        c.directorySharingDevices = dirs;
        if (![c validateWithError:&e]) return problem(@"the microVM settings were refused", e);

        vm_stopped = 0;
        queue = dispatch_queue_create("linack.vm", DISPATCH_QUEUE_SERIAL);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSError *failed = nil;
        waiting = [NSMutableArray new]; arrived = dispatch_semaphore_create(0); door = [LinackDoor new];
        listener = [[VZVirtioSocketListener alloc] init]; listener.delegate = door;
        uint32_t out = [o[@"out"] unsignedIntValue];
        dispatch_async(queue, ^{
            vm = [[VZVirtualMachine alloc] initWithConfiguration:c queue:queue];
            if (out) [(VZVirtioSocketDevice *)vm.socketDevices.firstObject setSocketListener:listener forPort:out];
            [vm startWithCompletionHandler:^(NSError *x) { failed = x; dispatch_semaphore_signal(done); }];
        });
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (failed) return problem(@"the microVM did not start", failed);
        return clack_str_from_cstr("");
    }
}

int64_t lk_vm_connect_timeout(int64_t to, int64_t timeout_ms) {
    @autoreleasepool {
        if (!queue) return -1;
        int64_t limit = timeout_ms > 0 ? timeout_ms : 10000;
        int64_t deadline = lk_mono_ms() + limit;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        NSLock *mu = [NSLock new];
        __block int fd = -1;
        __block BOOL abandoned = NO;
        dispatch_async(queue, ^{
            VZVirtioSocketDevice *s = (VZVirtioSocketDevice *)vm.socketDevices.firstObject;
            if (!s || vm.state != VZVirtualMachineStateRunning) { dispatch_semaphore_signal(done); return; }
            [s connectToPort:(uint32_t)to completionHandler:^(VZVirtioSocketConnection *x, NSError *e) {
                (void)e;
                [mu lock];
                if (x && !abandoned) { fd = fcntl(x.fileDescriptor, F_DUPFD_CLOEXEC, 3); }
                if (x) [x close];
                [mu unlock];
                dispatch_semaphore_signal(done);
            }];
        });
        while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)) != 0) {
            if (!lk_vm_running() || lk_mono_ms() >= deadline) {
                [mu lock]; abandoned = YES; [mu unlock];
                return -1;
            }
        }
        return fd;
    }
}

int64_t lk_vm_connect(int64_t to) {
    return lk_vm_connect_timeout(to, 10000);
}

int64_t lk_vm_accept(void) {
    for (;;) {
        dispatch_semaphore_wait(arrived, DISPATCH_TIME_FOREVER);
        @autoreleasepool {
            @synchronized(waiting) {
                if (waiting.count > 0) {
                    int fd = waiting.firstObject.intValue;
                    [waiting removeObjectAtIndex:0];
                    return fd;
                }
                if (vm_stopped) return -1;
            }
        }
    }
}

ClackString lk_vm_share(ClackString tag, ClackString path, int64_t ro) {
    @autoreleasepool {
        if (!queue) return clack_str_from_cstr("the microVM is not running");
        NSString *t = [[NSString alloc] initWithBytes:tag.data length:tag.len encoding:NSUTF8StringEncoding];
        NSString *p = [[NSString alloc] initWithBytes:path.data length:path.len encoding:NSUTF8StringEncoding];
        __block BOOL found = NO;
        dispatch_sync(queue, ^{
            for (VZDirectorySharingDevice *d in vm.directorySharingDevices) {
                VZVirtioFileSystemDevice *f = (VZVirtioFileSystemDevice *)d;
                if ([f.tag isEqualToString:@"vols"]) {
                    if (p.length) {
                        vol_dirs[t] = [[VZSharedDirectory alloc] initWithURL:file(p) readOnly:ro != 0];
                    } else {
                        [vol_dirs removeObjectForKey:t];
                    }
                    f.share = [[VZMultipleDirectoryShare alloc] initWithDirectories:vol_dirs];
                    found = YES;
                    break;
                }
            }
        });
        return clack_str_from_cstr(found ? "" : "the microVM has no shared folder device");
    }
}

int64_t lk_vm_running(void) {
    if (!queue) return 0;
    __block int64_t on = 0;
    dispatch_sync(queue, ^{ on = vm.state == VZVirtualMachineStateRunning; });
    return on;
}

void lk_vm_stop(void) {
    if (!queue) return;
    @synchronized(waiting) {
        vm_stopped = 1;
        for (NSNumber *n in waiting) close(n.intValue);
        [waiting removeAllObjects];
    }
    if (arrived) dispatch_semaphore_signal(arrived);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(queue, ^{
        if (!vm.canStop) { dispatch_semaphore_signal(done); return; }
        [vm stopWithCompletionHandler:^(NSError *e) { (void)e; dispatch_semaphore_signal(done); }];
    });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
}
