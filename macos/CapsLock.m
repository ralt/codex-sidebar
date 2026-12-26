// Optional macOS companion for codex-sidebar-caps-lock-mode.
// The editor sends only its focus state. No key events are monitored.
#import <AppKit/AppKit.h>
#import <IOKit/hid/IOHIDUsageTables.h>
#import <IOKit/hidsystem/IOHIDEventSystemClient.h>
#import <IOKit/hidsystem/IOHIDServiceClient.h>
#import <unistd.h>

static NSString *const source = @"HIDKeyboardModifierMappingSrc";
static NSString *const destination = @"HIDKeyboardModifierMappingDst";
static CFStringRef const mappingKey = CFSTR("UserKeyMapping");
static IOHIDEventSystemClientRef client;
static NSMutableArray *owned;
static NSDictionary *binding;
static BOOL requested;

static NSArray *mappings(IOHIDServiceClientRef keyboard) {
    id value = CFBridgingRelease(IOHIDServiceClientCopyProperty(keyboard, mappingKey));
    return value ?: @[];
}

static void restore(void) {
    for (id device in [owned copy]) {
        IOHIDServiceClientRef keyboard = (__bridge IOHIDServiceClientRef)device;
        NSMutableArray *current = [mappings(keyboard) mutableCopy];
        // Retain changes made by other software while the panel had focus.
        if ([current containsObject:binding]) {
            [current removeObject:binding];
            if (!IOHIDServiceClientSetProperty(keyboard, mappingKey, (__bridge CFArrayRef)current)) {
                fputs("Could not restore Caps Lock\n", stderr);
                continue;
            }
        }
        [owned removeObject:device];
    }
}

static void update(void) {
    if (!requested || NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != getppid()) {
        restore();
        return;
    }
    NSArray *services = CFBridgingRelease(IOHIDEventSystemClientCopyServices(client));
    for (id device in services) {
        IOHIDServiceClientRef keyboard = (__bridge IOHIDServiceClientRef)device;
        if (!IOHIDServiceClientConformsTo(keyboard, kHIDPage_GenericDesktop, kHIDUsage_GD_Keyboard))
            continue;
        NSArray *current = mappings(keyboard);
        // Do not replace a pre-existing Caps Lock remap.
        if ([[current valueForKey:source] containsObject:binding[source]]) continue;
        NSArray *next = [current arrayByAddingObject:binding];
        if (IOHIDServiceClientSetProperty(keyboard, mappingKey, (__bridge CFArrayRef)next))
            [owned addObject:device];
        else
            fputs("Could not map Caps Lock to F18\n", stderr);
    }
}

int main(void) {
    @autoreleasepool {
        client = IOHIDEventSystemClientCreateSimpleClient(NULL);
        if (!client) return 1;
        owned = [NSMutableArray array];
        uint64_t page = (uint64_t)kHIDPage_KeyboardOrKeypad << 32;
        binding = @{source: @(page | kHIDUsage_KeyboardCapsLock),
                    destination: @(page | kHIDUsage_KeyboardF18)};

        // Restore on app switches even if Emacs is busy or suspended.
        [NSWorkspace.sharedWorkspace.notificationCenter
            addObserverForName:NSWorkspaceDidActivateApplicationNotification
            object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) { update(); }];

        dispatch_queue_t main = dispatch_get_main_queue();
        dispatch_source_t input = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, main);
        dispatch_source_set_event_handler(input, ^{
            char states[256];
            ssize_t length = read(STDIN_FILENO, states, sizeof states);
            if (length <= 0) {
                restore();
                exit(0);
            }
            requested = states[length - 1] == '1';
            update();
        });
        dispatch_resume(input);

        // A pipe closes on editor exit, including a crash. Also handle
        // explicit termination by Emacs without doing IOKit work in a signal.
        NSMutableArray *sources = [NSMutableArray arrayWithObject:input];
        for (NSNumber *number in @[@(SIGHUP), @(SIGINT), @(SIGTERM)]) {
            int sig = number.intValue;
            signal(sig, SIG_IGN);
            dispatch_source_t stop = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, main);
            dispatch_source_set_event_handler(stop, ^{ restore(); exit(0); });
            dispatch_resume(stop);
            [sources addObject:stop];
        }
        [[NSRunLoop currentRunLoop] run];
        restore();
        CFRelease(client);
    }
    return 0;
}
