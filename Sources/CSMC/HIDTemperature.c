#include "CSMC.h"
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <math.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>
// Optional adapter for userspace HID temperature events.
// Read vendor temperature sensors only: page 0xff00, usage 5.
typedef CFTypeRef (*FandyHIDCreate)(CFAllocatorRef);
typedef CFArrayRef (*FandyHIDServices)(CFTypeRef);
typedef CFTypeRef (*FandyHIDProperty)(CFTypeRef,CFStringRef);
typedef CFTypeRef (*FandyHIDEvent)(CFTypeRef,int,int64_t,int);
typedef double (*FandyHIDValue)(CFTypeRef,int);
static struct {
    FandyHIDServices services; FandyHIDProperty property; FandyHIDEvent event; FandyHIDValue value;
    CFTypeRef client;
} fandy_hid;
static os_unfair_lock fandy_hid_lock = OS_UNFAIR_LOCK_INIT;
// One event-system client per process: creating and tearing one down costs more
// CPU than the readings themselves. Each call still copies the current service list.
static void fandy_hid_load(void) {
    void *library=dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY|RTLD_LOCAL);
    if (!library) return;
    FandyHIDCreate create=(FandyHIDCreate)dlsym(library,"IOHIDEventSystemClientCreate");
    fandy_hid.services=(FandyHIDServices)dlsym(library,"IOHIDEventSystemClientCopyServices");
    fandy_hid.property=(FandyHIDProperty)dlsym(library,"IOHIDServiceClientCopyProperty");
    fandy_hid.event=(FandyHIDEvent)dlsym(library,"IOHIDServiceClientCopyEvent");
    fandy_hid.value=(FandyHIDValue)dlsym(library,"IOHIDEventGetFloatValue");
    if (create&&fandy_hid.services&&fandy_hid.property&&fandy_hid.event&&fandy_hid.value) fandy_hid.client=create(NULL);
    // IOKit stays loaded for the process lifetime; the client keeps it in use.
}
CFArrayRef fandy_hid_temperatures(CFSetRef names) {
    CFMutableArrayRef result=CFArrayCreateMutable(NULL,0,&kCFTypeArrayCallBacks);
    if (names && CFSetGetCount(names)==0) return result;
    static dispatch_once_t once;
    dispatch_once(&once,^{ fandy_hid_load(); });
    if (!fandy_hid.client) return result;
    os_unfair_lock_lock(&fandy_hid_lock);
    CFArrayRef list=fandy_hid.services(fandy_hid.client);
    if (list) for (CFIndex i=0;i<CFArrayGetCount(list);i++) {
        CFTypeRef service=CFArrayGetValueAtIndex(list,i);
        CFTypeRef page=fandy_hid.property(service,CFSTR("PrimaryUsagePage")),usage=fandy_hid.property(service,CFSTR("PrimaryUsage"));
        int p=0,u=0;
        if (page&&CFGetTypeID(page)==CFNumberGetTypeID()) CFNumberGetValue(page,kCFNumberIntType,&p);
        if (usage&&CFGetTypeID(usage)==CFNumberGetTypeID()) CFNumberGetValue(usage,kCFNumberIntType,&u);
        if(page)CFRelease(page);if(usage)CFRelease(usage);
        if(p!=0xff00||u!=5)continue;
        CFTypeRef name=fandy_hid.property(service,CFSTR("Product"));
        if (!name||CFGetTypeID(name)!=CFStringGetTypeID()||(names&&!CFSetContainsValue(names,name))) { if(name)CFRelease(name); continue; }
        // Each event copy is a round trip to the sensor driver; skip services nobody asked for.
        CFTypeRef sample=fandy_hid.event(service,15,0,0);
        if(sample) {
            double degrees=fandy_hid.value(sample,15<<16);
            if(isfinite(degrees)&&degrees>0&&degrees<150) {
                CFNumberRef number=CFNumberCreate(NULL,kCFNumberDoubleType,&degrees);
                const void *keys[]={CFSTR("name"),CFSTR("celsius")},*values[]={name,number};
                CFDictionaryRef record=CFDictionaryCreate(NULL,keys,values,2,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
                CFArrayAppendValue(result,record);CFRelease(record);CFRelease(number);
            }
            CFRelease(sample);
        }
        CFRelease(name);
    }
    if(list)CFRelease(list);
    os_unfair_lock_unlock(&fandy_hid_lock);
    return result;
}
