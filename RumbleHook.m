#import <Foundation/Foundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
#import "RuntimeFingerprints.h"
#import "RumbleStrength.h"

static intptr_t slide;
static BOOL testing;
static BOOL forceGeneric;
static float strength = 1;
static unsigned long bases, updates, patterns;
static unsigned long eventCalls, dynamicCalls, patternCalls;
static id (*eventInit)(id,SEL,NSString *,float);
static id (*dynamicInit)(id,SEL,NSString *,float,NSTimeInterval);
static id (*patternInit)(id,SEL,NSArray *,NSArray *,NSError **);

static void logLine(const char *message) {
 const char *path=getenv("DS_RUMBLE_HOOK_LOG");
 if (!path) return;
 FILE *file=fopen(path,"a");
 if (file) { fprintf(file,"pid=%d %s\n",getpid(),message); fclose(file); }
}
static BOOL callerMatches(void *caller,uintptr_t address) {
 return testing || forceGeneric || (uintptr_t)caller-(uintptr_t)slide==address;
}
static id newEvent(id self,SEL selector,NSString *identifier,float value) {
 if (++eventCalls<=3) { char line[192];snprintf(line,sizeof(line),"EVENT API caller=%p slide=%p id=%s value=%g",__builtin_return_address(0),(void *)slide,[identifier UTF8String],value);logLine(line); }
 if ([identifier isEqualToString:CHHapticEventParameterIDHapticIntensity] && callerMatches(__builtin_return_address(0),0x103dcf688)) {
  value=1; bases++; if(bases<=2) logLine("BASE event intensity set to 1");
 }
 return eventInit(self,selector,identifier,value);
}
static id newDynamic(id self,SEL selector,NSString *identifier,float value,NSTimeInterval time) {
 if (++dynamicCalls<=3) { char line[192];snprintf(line,sizeof(line),"DYNAMIC API caller=%p id=%s value=%g",__builtin_return_address(0),[identifier UTF8String],value);logLine(line); }
 if ([identifier isEqualToString:CHHapticDynamicParameterIDHapticIntensityControl] && callerMatches(__builtin_return_address(0),0x103dcf62c)) {
  value=DSRumbleIntensity(value,strength); updates++;
  if(updates<=3) logLine("DYNAMIC game intensity boosted");
 }
 return dynamicInit(self,selector,identifier,value,time);
}
static id newPattern(id self,SEL selector,NSArray *events,NSArray *parameters,NSError **error) {
 if (++patternCalls<=3)logLine("PATTERN API called");
 if (callerMatches(__builtin_return_address(0),0x103dcf730)) {
  CHHapticDynamicParameter *zero=[[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:0 relativeTime:0];
  NSArray *controlled=parameters?[parameters arrayByAddingObject:zero]:@[zero];
  id result=patternInit(self,selector,events,controlled,error);
  [zero release]; patterns++; if(patterns<=2)logLine("PATTERN initialized silent");
  return result;
 }
 return patternInit(self,selector,events,parameters,error);
}
static IMP replace(Class cls,SEL selector,IMP implementation) {
 Method method=class_getInstanceMethod(cls,selector);
 if(!method)return NULL;
 return method_setImplementation(method,implementation);
}
__attribute__((constructor)) static void install(void) {
 @autoreleasepool {
  const char *imageZero=_dyld_get_image_name(0);
  BOOL foundMain=NO;
  for(uint32_t index=0; index<_dyld_image_count(); index++) {
   const struct mach_header *header=_dyld_get_image_header(index);
   if(header && header->filetype==MH_EXECUTE) {slide=_dyld_get_image_vmaddr_slide(index);foundMain=YES;break;}
  }
  if(!foundMain) {logLine("ERROR: main executable image not found");return;}
  char imageMessage[512];snprintf(imageMessage,sizeof(imageMessage),"MAIN slide=%p; dyld image zero=%s",(void *)slide,imageZero?imageZero:"?");logLine(imageMessage);
  testing=getenv("DS_RUMBLE_HOOK_TEST") && [[[NSProcessInfo processInfo] processName] isEqualToString:@"DSRumbleHookTest"];
  if (!testing && ![[[[NSBundle mainBundle] executablePath] lastPathComponent] isEqualToString:@"DeathStranding"]) return;
  strength=DSRumbleStrength(getenv("DS_RUMBLE_STRENGTH"));
  BOOL verified=DSMatchesMemory(DSRumbleBaseAddress+slide,DSRumbleBaseBytes,sizeof(DSRumbleBaseBytes)) &&
      DSMatchesMemory(DSRumbleDynamicAddress+slide,DSRumbleDynamicBytes,sizeof(DSRumbleDynamicBytes)) &&
      DSMatchesMemory(DSRumblePatternAddress+slide,DSRumblePatternBytes,sizeof(DSRumblePatternBytes));
  const char *force=getenv("DS_RUMBLE_FORCE_GENERIC");
  forceGeneric=!verified && force && strcmp(force,"1")==0;
  if(!testing && !verified && !forceGeneric){logLine("RUMBLE unavailable: game call-site fingerprints differ; game launch allowed");return;}
  char settingsLine[128];snprintf(settingsLine,sizeof(settingsLine),"RUMBLE enabled strength=%g callsites=%s",strength,testing?"test":(forceGeneric?"generic-experimental":"verified"));logLine(settingsLine);
  logLine("LOADED haptics library; original game files unchanged");
  eventInit=(void *)replace([CHHapticEventParameter class],@selector(initWithParameterID:value:),(IMP)newEvent);
  dynamicInit=(void *)replace([CHHapticDynamicParameter class],@selector(initWithParameterID:value:relativeTime:),(IMP)newDynamic);
  patternInit=(void *)replace([CHHapticPattern class],@selector(initWithEvents:parameters:error:),(IMP)newPattern);
  if(eventInit && dynamicInit && patternInit)logLine("HOOKS v3 installed; main executable ASLR located by MH_EXECUTE");
  else logLine("ERROR: one or more methods could not be found");
 }
}
__attribute__((destructor)) static void report(void) {
 char message[160];snprintf(message,sizeof(message),"TOTAL bases=%lu dynamic_updates=%lu silent_patterns=%lu",bases,updates,patterns);logLine(message);
}
