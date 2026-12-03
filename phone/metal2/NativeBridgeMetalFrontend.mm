// SPDX-License-Identifier: MIT
// Native Metal API frontend over the bridge (bridge/NativeMetalObjects.h): the metal2vulkan runtime on Turnip, on the Adreno 740 through
// NativeAdreno. Same shape as the offline frontend: the device is a dynamically allocated subclass of the target's own _MTLDevice that
// only adds this file's implementations; every other object is an own class answering the Metal protocol methods it implements.
// Every result comes from the runtime and the GPU: a refused call returns nil/NO with the runtime's reason, an encoder call the runtime
// refuses fails its command buffer (status Error, handlers run) instead of being dropped. A selector this frontend does not implement is
// reported through the missing-selector hook before the usual exception, so a hardware run names the gap.
// Shared events work within this process (no cross-process handle yet). Not yet implemented here: heaps, argument buffers, indirect commands, drawables/presentation.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dispatch/dispatch.h>
#include <algorithm>
#include <atomic>
#include <mutex>
#include <pthread.h>
#include <string>
#include <string.h>
#include <unordered_map>
#include <vector>
#include <sys/mman.h>
#include <stdlib.h>
#include <unistd.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <mach/mach.h>
#include "bridge/NativeMetalObjects.h"
#include "NativeBridgeMetalFrontend.h"

extern "C" void sys_dcache_flush(void *start, size_t length);
extern "C" void sm2_bo_cache_stats(char *out, size_t size);

static NmbDevice *gDevice;
static id gDeviceObject;
static uint64_t gRegistryID;
static NSString *gName;
static void (*gMissing)(const char *, const char *);

// What this device has been asked and refused, for the plugin's status line (native_bridge_metal_status): commits, render/compute pipelines made,
// refusals, and the last two refusals' texts. Counters only; nothing here changes a result.
static std::atomic<uint64_t> gCommits,gCommitFailures,gPipelines,gProblems,gCompleted;
// What the render server actually asks of the GPU (int-141: 59 commits in 200 s, and a desktop that behaves like CPU compositing): render passes,
// draws, the pixels of their first colour attachment, compute dispatches, blits and the largest pass (pixels).
static std::atomic<uint64_t> gPasses,gDraws,gPassPixels,gDispatches,gBlits,gBiggestPass,gFullScreenPasses,gResolves,gSurfaceImportLogs,gPassProbes,gViewportProbes,gScissorProbes,gPresentCalls;
// Handlers and presentations added after the runtime already scheduled or completed a command
// buffer: Metal still runs them, and a first-frame callback that arrives late must not be lost.
// The presented surface and the last resolve surface say whether the app presents the frame the
// runtime wrote.
static std::atomic<uint64_t> gLateScheduled,gLateCompleted,gMissingPresentations,gPresentSurfaceMismatches;
static std::atomic<uint32_t> gLastResolveSurface;
// Where the time goes on the CPU side of the bridge: pipeline, library and function creation (count, total and slowest, in microseconds), and the
// last commits with what each held and how long the GPU took (commit to completion).
static uint64_t nowUs() {return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1000;}
struct Timed {std::atomic<uint64_t> count{0},total{0},slowest{0};
 void add(uint64_t began){const uint64_t took=nowUs()-began;count++;total+=took;uint64_t seen=slowest.load();while(took>seen && !slowest.compare_exchange_weak(seen,took)){}}};
static Timed gTimePipeline,gTimeLibrary,gTimeFunction,gTimeEncodeToCommit;
static Timed gTimeWaitScheduled,gTimeWaitCompleted;
static Timed gTimeResourceWait;
static std::atomic<uint64_t> gResourceChecks,gResourceSkipped;
static Timed gTimeSurfaceFlush;
static std::atomic<uint64_t> gSurfaceFlushBytes,gSurfaceFlushDuplicates;
struct EncodedWork {uint32_t passes,draws,dispatches,blits;uint64_t pixels;};
struct CommitRecord {uint64_t committedUs=0,callbackUs=0,ageUs=0,mapRestores=0;int64_t scheduledUs=-1;uint32_t index=0;EncodedWork work={};};
static CommitRecord gCommitRing[32];
static std::mutex gCommitLock;
static std::mutex gProblemLock;
static char gLastProblems[2][200];
static void noteProblem(NSString *what) {
 gProblems++;
 std::lock_guard<std::mutex> lock(gProblemLock);
 memcpy(gLastProblems[1],gLastProblems[0],sizeof gLastProblems[0]);
 strlcpy(gLastProblems[0],what.UTF8String?:"?",sizeof gLastProblems[0]);
}
extern "C" void sm2_logs(const char *);
#define NBLOG(...) do{NSString *nbText=[NSString stringWithFormat:__VA_ARGS__];sm2_logs(nbText.UTF8String);noteProblem(nbText);}while(0)
// The pixel formats textures were asked for (first eight distinct), with how many were refused: native_bridge_metal_formats.
static uint32_t gFormats[8];static unsigned gFormatCount;static std::atomic<uint64_t> gTextureRefusals;
static void noteFormat(uint32_t format,bool made) {
 std::lock_guard<std::mutex> lock(gProblemLock);
 if(!made)gTextureRefusals++;
 for(unsigned i=0;i<gFormatCount;i++)if(gFormats[i]==format)return;
 if(gFormatCount<8)gFormats[gFormatCount++]=format;
}
static NSError *nbError(NSString *why) {
 return [NSError errorWithDomain:@"org.blu-sharky.native-metal" code:-1 userInfo:@{NSLocalizedDescriptionKey:why?:@"refused"}];
}
static NSString *lastError() {return [NSString stringWithUTF8String:nmb_last_error()];}
// The render pipeline journal: one line per render pipeline creation (when, on which thread, how long, the outcome, both functions with
// every constant value, the attachments, blending and vertex descriptor) appended to pipelines.log in the runtime's cache directory, which
// the board log exports with the caches (CacheExport.h): every pipeline a boot made, or was refused, can be made again on the host.
static std::mutex gJournalLock;
static std::string gJournalPath;
static uint64_t gJournalBegan;
static void journal(const std::string &line) {
 if(gJournalPath.empty())return;
 std::lock_guard<std::mutex> lock(gJournalLock);
 if(FILE *f=fopen(gJournalPath.c_str(),"a")){fwrite(line.data(),1,line.size(),f);fputc('\n',f);fclose(f);}
}

@interface NBObject : NSObject
@property(atomic,copy) NSString *label;
@end
@implementation NBObject
- (id<MTLDevice>)device {return gDeviceObject;}
// Metal SPI (Metal Performance Shaders asks every encoder and command buffer): an identity for its traces.
- (uint64_t)globalTraceObjectID {return (uint64_t)(uintptr_t)self;}
- (void)doesNotRecognizeSelector:(SEL)selector {
 if(gMissing)gMissing(class_getName(object_getClass(self)),sel_getName(selector));
 noteProblem([NSString stringWithFormat:@"missing %s %s",class_getName(object_getClass(self)),sel_getName(selector)]);
 [super doesNotRecognizeSelector:selector];
}
@end

// ---- resources ----
// The wait takes a strong snapshot of already-committed buffers; new commits require the
// caller's usual resource synchronization. Storage dependency checks are in the runtime.
static NSMutableSet *gInFlight;
static void waitForResource(id resource);
// Resource SPI the runtime has no state for: no protected content (Metal's default options), and no owner transfer
// (memory attribution is the kernel driver's, by the importing task), refused as not supported.
#define NB_RESOURCE_SPI \
- (uint64_t)protectionOptions {return 0;} \
- (id<MTLHeap>)heap {return _parentHeap;} \
- (BOOL)isAliasable {return NO;} \
- (int)setOwnerWithIdentity:(unsigned)identity {(void)identity;return 46; /* KERN_NOT_SUPPORTED */} \
- (void)waitUntilComplete {waitForResource(self);}
@interface NBBuffer : NBObject
@property(nonatomic) NmbBuffer *handle;
@property(nonatomic) MTLResourceOptions options;
@property(nonatomic,copy) void (^deallocator)(void *,NSUInteger);
@property(nonatomic) void *wrapped;
@property(nonatomic) IOSurfaceRef surfaceOwner; // keeps a shared import's CPU mapping alive
@property(nonatomic,strong) id<MTLHeap> parentHeap;   // the heap that made the buffer, nil otherwise
@property(nonatomic) NSUInteger heapOffset;
@end
@interface NBTexture : NBObject
@property(nonatomic) NmbTexture *handle;
@property(nonatomic) NmbTextureDescriptor descriptor;
@property(nonatomic,strong) NBBuffer *buffer;
@property(nonatomic) IOSurfaceRef surface;
@property(nonatomic) NSUInteger offset,rowBytes;
@property(nonatomic,strong) id<MTLTexture> parent;
@property(nonatomic,strong) id<MTLHeap> parentHeap;
@property(nonatomic) NSUInteger heapOffset;
@end
@implementation NBBuffer
- (void)dealloc {
 const NSUInteger length=nmb_buffer_length(_handle);nmb_buffer_release(_handle);
 if(_deallocator)_deallocator(_wrapped,length);
 if(_surfaceOwner)CFRelease(_surfaceOwner);
}
- (NSUInteger)length {return nmb_buffer_length(_handle);}
- (void *)contents {return nmb_buffer_contents(_handle);}
- (uint64_t)gpuAddress {return nmb_buffer_gpu_address(_handle);}
- (MTLResourceOptions)resourceOptions {return _options;}
- (MTLStorageMode)storageMode {return (MTLStorageMode)((_options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);}
- (MTLCPUCacheMode)cpuCacheMode {return (MTLCPUCacheMode)((_options&MTLResourceCPUCacheModeMask)>>MTLResourceCPUCacheModeShift);}
- (MTLHazardTrackingMode)hazardTrackingMode {return (MTLHazardTrackingMode)((_options&MTLResourceHazardTrackingModeMask)>>MTLResourceHazardTrackingModeShift);}
- (void)didModifyRange:(NSRange)range {(void)range;}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
 const uint64_t answer=nmb_buffer_set_purgeable_state(_handle,state);
 if(!answer)NBLOG(@"native-metal: buffer setPurgeableState refused: %@",lastError());
 return (MTLPurgeableState)answer;
}
- (NSUInteger)allocatedSize {return nmb_buffer_length(_handle);}
- (IOSurfaceRef)iosurface {return nullptr;}   // a buffer is never the backing of a surface here (surfaces back textures)
NB_RESOURCE_SPI
@end
// Reuse only an import still held by a texture/view or pending command. Weak
// values never extend a GPU allocation's lifetime. The strong buffer snapshot
// and its retained surface prevent object/address reuse during a hit. A new
// mapping, allocation identity or size needs a separate import; ordinary
// caller-owned no-copy buffers do not enter this cache.
static NSMapTable<NSValue *,NBBuffer *> *gSurfaceImports;
static std::mutex gSurfaceImportLock;
static NBBuffer *surfaceBuffer(IOSurfaceRef surface,void *base,size_t bytes) {
 struct Key {uint64_t identity,address,bytes;};
 const Key value={IOSurfaceGetID(surface),(uintptr_t)base,bytes};
 NSValue *key=value.identity?[NSValue valueWithBytes:&value objCType:@encode(Key)]:nil;
 std::lock_guard<std::mutex> lock(gSurfaceImportLock);
 if(!gSurfaceImports)gSurfaceImports=[NSMapTable strongToWeakObjectsMapTable];
 NBBuffer *buffer=key?[gSurfaceImports objectForKey:key]:nil;
 if(buffer)return buffer;
 NmbBuffer *handle=nmb_buffer_new_no_copy(gDevice,base,bytes,MTLResourceStorageModeShared);
 if(!handle){NBLOG(@"native-metal: surface import refused: %@",lastError());return nil;}
 buffer=[NBBuffer new];buffer.handle=handle;buffer.options=MTLResourceStorageModeShared;
 buffer.surfaceOwner=(IOSurfaceRef)CFRetain(surface);
 if(key) {
  // Bound metadata without retaining old frames. Evicting an association is
  // harmless: its owners still retain the actual import until their own end.
  if(gSurfaceImports.count>=256) {
   for(NSValue *old in gSurfaceImports.keyEnumerator.allObjects)
    if(![gSurfaceImports objectForKey:old])[gSurfaceImports removeObjectForKey:old];
   if(gSurfaceImports.count>=256)[gSurfaceImports removeObjectForKey:gSurfaceImports.keyEnumerator.nextObject];
  }
  [gSurfaceImports setObject:buffer forKey:key];
 }
 return buffer;
}
// Channel-sampled mean of a surface: the compositor's view of a drawable in the same units as
// the display probe, so a grey sample can be attributed to the surface or to the composition.
static bool surfaceMean(IOSurfaceRef surface,double mean[3]) {
 if(!surface)return false;
 const size_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface),pitch=IOSurfaceGetBytesPerRow(surface);
 const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(surface);
 if(!base || !width || !height || pitch<width*4)return false;
 // The GPU wrote this surface; without touching the cache the CPU may read stale texels.
 sys_dcache_flush((void *)base,IOSurfaceGetAllocSize(surface));
 uint64_t sum[3]={0,0,0},samples=0;
 for(size_t y=0;y<height;y+=32)for(size_t x=0;x<width;x+=32){
  const uint8_t *p=base+y*pitch+x*4;
  sum[0]+=p[0];sum[1]+=p[1];sum[2]+=p[2];samples++;
 }
 if(!samples)return false;
 mean[0]=sum[0]/(double)samples;mean[1]=sum[1]/(double)samples;mean[2]=sum[2]/(double)samples;
 return true;
}
static bool textureDescriptor(MTLTextureDescriptor *d,NmbTextureDescriptor *out) {
 if(!d)return false;
 *out={(uint64_t)d.textureType,(uint64_t)d.pixelFormat,d.width,d.height,d.depth,d.mipmapLevelCount,d.sampleCount,d.arrayLength,(uint64_t)d.usage,(uint64_t)d.resourceOptions};
 return true;
}
// Maps' 4x MSAA render targets are the largest GPU allocations the map makes: 43.8 MB each at
// 1125x2436, against the kernel's 944 MB GPU pool. A transient multisample attachment needs no RAM
// between passes: Turnip's Darwin backend gives a lazily allocated image a GPU range alone until a
// pass loads or stores it (the same memory Metal's memoryless storage uses). Opt in with this file,
// so a pass whose store action needs the attachment's contents is not refused before the store
// actions have been read from the log. The check is cached per process: create the file, then
// relaunch the app.
static std::atomic<uint64_t> gMultisampleLogs;
static bool memorylessMultisampleEnabled(void) {
 static int enabled=-1;
 if(enabled<0) {
  const char *name=getprogname();
  enabled=access("/var/local/mtl2-memoryless-msaa",F_OK)==0 && name && strstr(name,"Maps")?1:0;
 }
 return enabled==1;
}
// Rewrite only a texture that is a multisample render target and nothing else: a color attachment
// Metal cannot sample (multisample textures are not sampled), whose contents the app can only
// resolve. A depth or stencil attachment is left alone: its pass may store it for a later test.
static bool memorylessMultisampleDescriptor(MTLTextureDescriptor *d,NmbTextureDescriptor *out) {
 if(!memorylessMultisampleEnabled() || d.sampleCount<2)return false;
 if(d.textureType!=MTLTextureType2DMultisample && d.textureType!=MTLTextureType2DMultisampleArray)return false;
 if(d.usage!=MTLTextureUsageRenderTarget)return false;
 const MTLStorageMode storage=(MTLStorageMode)((d.resourceOptions&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);
 if(storage!=MTLStorageModePrivate)return false;
 out->options=(out->options&~(uint64_t)MTLResourceStorageModeMask)|((uint64_t)MTLStorageModeMemoryless<<MTLResourceStorageModeShift);
 return true;
}
@implementation NBTexture
- (void)dealloc {nmb_texture_release(_handle);if(_surface)CFRelease(_surface);}
- (MTLTextureType)textureType {return (MTLTextureType)_descriptor.type;}
- (MTLPixelFormat)pixelFormat {return (MTLPixelFormat)_descriptor.format;}
- (NSUInteger)width {return _descriptor.width;}
- (NSUInteger)height {return _descriptor.height;}
- (NSUInteger)depth {return _descriptor.depth;}
- (NSUInteger)mipmapLevelCount {return _descriptor.levels;}
- (NSUInteger)sampleCount {return _descriptor.samples;}
- (NSUInteger)arrayLength {return _descriptor.array_length;}
- (MTLTextureUsage)usage {return (MTLTextureUsage)_descriptor.usage;}
- (MTLResourceOptions)resourceOptions {return (MTLResourceOptions)_descriptor.options;}
- (MTLStorageMode)storageMode {return (MTLStorageMode)((_descriptor.options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);}
- (MTLCPUCacheMode)cpuCacheMode {return (MTLCPUCacheMode)((_descriptor.options&MTLResourceCPUCacheModeMask)>>MTLResourceCPUCacheModeShift);}
- (BOOL)isFramebufferOnly {return NO;}
- (IOSurfaceRef)iosurface {return _surface;}
- (NSUInteger)iosurfacePlane {return 0;}
- (id<MTLBuffer>)buffer {return _surface?nil:(id<MTLBuffer>)_buffer;}
- (NSUInteger)bufferOffset {return _offset;}
- (NSUInteger)bufferBytesPerRow {return _rowBytes;}
- (id<MTLTexture>)parentTexture {return _parent;}
- (NSUInteger)rotation {return 0;}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
 const uint64_t answer=nmb_texture_set_purgeable_state(_handle,state);
 if(!answer)NBLOG(@"native-metal: texture setPurgeableState refused: %@",lastError());
 return (MTLPurgeableState)answer;
}
NB_RESOURCE_SPI
- (id<MTLTexture>)view:(NmbTexture *)handle {
 if(!handle){NBLOG(@"native-metal: texture view refused: %@",lastError());return nil;}
 NBTexture *view=[NBTexture new];view.handle=handle;NmbTextureDescriptor descriptor;nmb_texture_describe(handle,&descriptor);view.descriptor=descriptor;
 view.parent=(id<MTLTexture>)self;view.buffer=_buffer;view.offset=_offset;view.rowBytes=_rowBytes;
 if(_surface)view.surface=(IOSurfaceRef)CFRetain(_surface);
 return (id<MTLTexture>)view;
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)format {
 return [self view:nmb_texture_new_view(_handle,format,0,nullptr,nullptr,true)];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)format textureType:(MTLTextureType)type levels:(NSRange)levels slices:(NSRange)slices {
 const uint64_t l[2]={levels.location,levels.length},s[2]={slices.location,slices.length};
 return [self view:nmb_texture_new_view(_handle,format,type,l,s,false)];
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image {
 const uint64_t region[6]={r.origin.x,r.origin.y,r.origin.z,r.size.width,r.size.height,r.size.depth};
 const uint64_t length=(r.size.depth>1?image*(r.size.depth-1):0)+row*r.size.height;
 if(!nmb_texture_replace(_handle,region,level,slice,bytes,row,image,length))NBLOG(@"native-metal: replaceRegion refused: %@",lastError());
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row {
 [self replaceRegion:r mipmapLevel:level slice:0 withBytes:bytes bytesPerRow:row bytesPerImage:row*r.size.height];
}
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice {
 const uint64_t region[6]={r.origin.x,r.origin.y,r.origin.z,r.size.width,r.size.height,r.size.depth};
 const uint64_t length=(r.size.depth>1?image*(r.size.depth-1):0)+row*r.size.height;
 if(!nmb_texture_get_bytes(_handle,bytes,row,image,length,region,level,slice))NBLOG(@"native-metal: getBytes refused: %@",lastError());
}
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level {
 [self getBytes:bytes bytesPerRow:row bytesPerImage:row*r.size.height fromRegion:r mipmapLevel:level slice:0];
}
@end
// A command can use many independent imports/views of one IOSurface. Their
// owners keep the mapping live through this phase. Maintain each exact CPU
// range once; no address identity or decision is carried into another phase
// or command, and distinct/partially overlapping ranges retain their calls.
static void flushSurfaces(NSMutableSet *surfaces) {
 if(!surfaces.count)return;
 std::vector<std::pair<uintptr_t,size_t>> ranges;
 ranges.reserve(surfaces.count);
 for(NBTexture *texture in surfaces)if(texture.surface)
  ranges.emplace_back(reinterpret_cast<uintptr_t>(IOSurfaceGetBaseAddress(texture.surface)),IOSurfaceGetAllocSize(texture.surface));
 std::sort(ranges.begin(),ranges.end());
 const auto last=std::unique(ranges.begin(),ranges.end());
 gSurfaceFlushDuplicates+=(uint64_t)(ranges.end()-last);
 for(auto it=ranges.begin();it!=last;++it) {
  const uint64_t began=nowUs();
  sys_dcache_flush(reinterpret_cast<void *>(it->first),it->second);
  gSurfaceFlushBytes+=it->second;gTimeSurfaceFlush.add(began);
 }
}
// A resolved drawable's bytes, read after the CPU cache invalidation `finish` does: a non-black
// mean here means the GPU wrote the map into the surface the layer displays. BGRA byte order.
static std::atomic<uint64_t> gSurfaceProbes;
// The compositor's display targets (backboardd imports 1125x2436 format-80 surfaces with usage
// ShaderRead|RenderTarget). Probing them says whether the window server's output holds the map.
static IOSurfaceRef gDisplaySurfaces[4];
static unsigned gDisplaySurfaceCount;
static std::mutex gDisplaySurfaceLock;
static bool isDisplaySurface(IOSurfaceRef surface) {
 if(!surface)return false;
 std::lock_guard<std::mutex> lock(gDisplaySurfaceLock);
 for(unsigned i=0;i<gDisplaySurfaceCount;i++)if(gDisplaySurfaces[i]==surface)return true;
 return false;
}
static void probeSurface(IOSurfaceRef surface,const char *what,uint32_t commit,bool completed) {
 if(!surface)return;
 const size_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface),row=IOSurfaceGetBytesPerRow(surface);
 const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(surface);
 if(!base || !width || !height || row<width*4){
  NBLOG(@"native-metal: %s probe commit %u: id %u has no mapping (%zux%zu row %zu)",what,commit,IOSurfaceGetID(surface),width,height,row);
  return;
 }
 uint64_t sum[4]={0},samples=0,nonblack=0;
 for(size_t y=0;y<height;y+=8)for(size_t x=0;x<width;x+=8){
  const uint8_t *p=base+y*row+x*4;
  sum[0]+=p[0];sum[1]+=p[1];sum[2]+=p[2];sum[3]+=p[3];samples++;
  if(p[0]+p[1]+p[2]>24)nonblack++;
 }
 const uint8_t *center=base+(height/2)*row+(width/2)*4;
 const uint8_t *top=base+(height/8)*row+(width/2)*4;
 NBLOG(@"native-metal: %s probe commit %u%s id %u %zux%zu row %zu mean %.1f %.1f %.1f %.1f nonblack %llu/%llu center %u,%u,%u,%u upper %u,%u,%u,%u",
       what,commit,completed?" (completed)":" (unsubmitted)",IOSurfaceGetID(surface),width,height,row,
       sum[0]/(double)samples,sum[1]/(double)samples,sum[2]/(double)samples,sum[3]/(double)samples,
       (unsigned long long)nonblack,(unsigned long long)samples,
       center[0],center[1],center[2],center[3],top[0],top[1],top[2],top[3]);
 // SWEETMTL_DUMP_DRAWABLE=1 writes the presented drawable itself, so the display strip can be
 // matched against the top or the centre rows of the exact frame the compositor was given.
 // Like the display dumps, the file must already exist and be writable by the app's uid.
 if(!strcmp(what,"drawable")) {
  const char *dumpEnv=getenv("SWEETMTL_DUMP_DRAWABLE");
  if(dumpEnv && *dumpEnv!='0') {
   static uint64_t lastDrawableDumpUs;
   static std::atomic<uint64_t> dumps;
   const uint64_t now=nowUs();
   const uint64_t n=dumps.load();
   // The first eight presented frames cover the map's first live drawable; the time throttle
   // keeps the later steady state from writing the file every frame.
   if(n<8 || now-lastDrawableDumpUs>40000000ULL) {
    dumps.store(n+1);
    lastDrawableDumpUs=now;
    char path[96];
    snprintf(path,sizeof path,"/var/local/drawable.raw");
    FILE *file=fopen(path,"wb");
    if(file) {
     const size_t bytes=row*height,wrote=fwrite(base,1,bytes,file);
     fclose(file);
     NBLOG(@"native-metal: drawable dump %s id %u %zux%zu %zu/%zu bytes",path,IOSurfaceGetID(surface),width,height,wrote,bytes);
    }
   }
  }
 }
 char bo[256];sm2_bo_cache_stats(bo,sizeof(bo));if(bo[0])NBLOG(@"native-metal: %s",bo);
}
static void probeResolvedSurface(IOSurfaceRef surface,uint32_t commit,bool completed) {
 probeSurface(surface,"surface",commit,completed);
}
static void probeDrawableSurface(IOSurfaceRef surface,uint32_t commit,bool completed) {
 probeSurface(surface,"drawable",commit,completed);
}
// The compositor's display targets, read after the command buffer's GPU completion rather than
// from the telemetry thread: a map here with a black scanout separates the compositor's output
// from the display engine's present. Writes /var/local/compositor-<id>.raw when SWEETMTL_COMPDUMP=1.
static void dumpCompositorDisplays(uint32_t commit) {
 const char *env=getenv("SWEETMTL_COMPDUMP");
 if(!env || !*env || *env=='0')return;
 static std::atomic<uint64_t> rounds;
 static std::atomic<uint64_t> lastUs;
 const uint64_t now=nowUs();
 uint64_t last=lastUs.load();
 if(now-last<5000000ULL)return;
 if(!lastUs.compare_exchange_strong(last,now))return;
 const uint64_t n=rounds.fetch_add(1);
 IOSurfaceRef surfaces[4];unsigned count=0;
 {
  std::lock_guard<std::mutex> lock(gDisplaySurfaceLock);
  count=gDisplaySurfaceCount;
  for(unsigned i=0;i<count;i++)surfaces[i]=(IOSurfaceRef)CFRetain(gDisplaySurfaces[i]);
 }
 for(unsigned i=0;i<count;i++) {
  IOSurfaceRef surface=surfaces[i];
  const size_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface),row=IOSurfaceGetBytesPerRow(surface);
  const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(surface);
  if(base && width && height && row>=width*4) {
   sys_dcache_flush((void *)base,IOSurfaceGetAllocSize(surface));
   uint64_t sum[3]={0},samples=0;
   for(size_t y=0;y<height;y+=8)for(size_t x=0;x<width;x+=8) {
    const uint8_t *p=base+y*row+x*4;
    sum[0]+=p[0];sum[1]+=p[1];sum[2]+=p[2];samples++;
   }
   const uint8_t *center=base+(height/2)*row+(width/2)*4;
   const uint8_t *upper=base+(height/8)*row+(width/2)*4;
   NBLOG(@"native-metal: compositor display probe commit %u n %llu id %u %zux%zu mean %.1f %.1f %.1f center %u,%u,%u upper %u,%u,%u",
         commit,(unsigned long long)n,IOSurfaceGetID(surface),width,height,
         sum[0]/(double)samples,sum[1]/(double)samples,sum[2]/(double)samples,
         center[0],center[1],center[2],upper[0],upper[1],upper[2]);
   char path[96];snprintf(path,sizeof path,"/var/local/compositor-%u.raw",IOSurfaceGetID(surface));
   FILE *file=fopen(path,"wb");
   if(file) {
    const size_t bytes=row*height,wrote=fwrite(base,1,bytes,file);
    fclose(file);
    NBLOG(@"native-metal: compositor display dump %s %zu/%zu bytes",path,wrote,bytes);
   }
  }
  CFRelease(surface);
 }
}
static NBTexture *textureOnBuffer(NBBuffer *buffer,MTLTextureDescriptor *d,NSUInteger offset,NSUInteger row,bool surface) {
 NmbTextureDescriptor descriptor;if(!buffer || !textureDescriptor(d,&descriptor))return nil;
 NmbTexture *handle=nmb_texture_new_on_buffer(buffer.handle,&descriptor,offset,row,surface);
 if(!handle){NBLOG(@"native-metal: texture over buffer refused: %@",lastError());return nil;}
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;
 texture.buffer=buffer;texture.offset=offset;texture.rowBytes=row;return texture;
}
@implementation NBBuffer (Textures)
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)row {
 return (id<MTLTexture>)textureOnBuffer(self,d,offset,row,false);
}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image {
 NmbTextureDescriptor descriptor;if(!textureDescriptor(d,&descriptor))return nil;
 NmbTexture *handle=nmb_texture_new_linear(self.handle,&descriptor,offset,row,image);
 if(!handle){NBLOG(@"native-metal: linear texture refused: %@",lastError());return nil;}
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;
 texture.buffer=self;texture.offset=offset;texture.rowBytes=row;return (id<MTLTexture>)texture;
}
@end

// ---- libraries, functions, states ----
@interface NBLibrary : NBObject
@property(nonatomic) NmbLibrary *handle;
@end
@interface NBFunction : NBObject
@property(nonatomic) NmbFunction *handle;
@property(nonatomic,copy) NSString *name;
@property(nonatomic) MTLFunctionType functionType;
@property(nonatomic) std::string constantsText;   // name:type:hex of each constant value it was specialized with (the journal's)
@end
@implementation NBFunction
- (void)dealloc {nmb_function_release(_handle);}
- (MTLFunctionOptions)options {return MTLFunctionOptionNone;}
@end
// The target's own accessors of MTLFunctionConstantValues (as the offline frontend reads them); their ABI is checked before any call.
@interface MTLFunctionConstantValues (NBOriginalConstantAccess)
- (NSArray *)newIndexedConstantArray;
- (NSArray *)newNamedConstantArray;
@end
@protocol NBOriginalConstantValue
- (NSUInteger)dataType;
- (void *)data;
- (NSUInteger)index;
- (NSString *)name;
@end
static bool methodABI(id object,SEL selector,const char *encoding) {
 Method method=class_getInstanceMethod(object_getClass(object),selector);
 return method && !strcmp(method_getTypeEncoding(method),encoding);
}
// Bytes of a function constant of MTLDataType `type`: lanes packed tightly, as metal2vulkan takes them (its CLI: bool3 = 3 bytes).
// 3-wide vectors added for iOS 16, whose QuartzCore specialises fixed_frag with uchar3 fc_color_opcodes0/1 (MTLDataTypeUChar3).
static uint64_t constantBytes(uint64_t type) {
 switch(type) {
  case 5:case 31:case 35:return 12;	/* float3, int3, uint3 */
  case 18:case 39:case 43:return 6;	/* half3, short3, ushort3 */
  case 47:case 51:case 55:return 3;	/* char3, uchar3, bool3 */
  case 83:case 87:return 24;		/* long3, ulong3 */
  case 3:case 29:case 33:return 4;
  case 4:case 30:case 34:return 8;
  case 6:case 32:case 36:return 16;
  case 16:case 37:case 41:return 2;
  case 17:case 38:case 42:return 4;
  case 19:case 40:case 44:return 8;
  case 45:case 49:case 53:return 1;
  case 46:case 50:case 54:return 2;
  case 48:case 52:case 56:return 4;
  case 81:case 85:return 8;
  case 82:case 86:return 16;
  case 84:case 88:return 32;
  default:return 0;
 }
}
static std::string quartzCoreCallers();
@implementation NBLibrary
- (void)dealloc {nmb_library_release(_handle);}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values error:(NSError **)error {
 if(!name || !values || !methodABI(values,@selector(newIndexedConstantArray),"@16@0:8") || !methodABI(values,@selector(newNamedConstantArray),"@16@0:8")) {
  NBLOG(@"native-metal: %@: unqualified function constant values (%s)",name,values?object_getClassName(values):"nil");
  if(error)*error=nbError(@"unqualified function constant values");return nil;
 }
 MTLFunctionConstantValues *snapshot=[values copy];
 NSArray *indexed=[snapshot newIndexedConstantArray],*named=[snapshot newNamedConstantArray];
 std::vector<NmbConstant> constants;
 for(unsigned group=0;group<2;group++)for(id value in (group?named:indexed)) {
  if(!methodABI(value,@selector(dataType),"Q16@0:8") || !methodABI(value,@selector(data),"^v16@0:8") ||
     !methodABI(value,group?@selector(name):@selector(index),group?"@16@0:8":"Q16@0:8")) {
   NBLOG(@"native-metal: %@: unqualified constant value ABI (%s)",name,object_getClassName(value));
   if(error)*error=nbError(@"unqualified constant value ABI");return nil;
  }
  id<NBOriginalConstantValue> v=value;
  const uint64_t bytes=constantBytes(v.dataType);
  if(!bytes || !v.data){NBLOG(@"native-metal: %@: constant type %lu is not qualified",name,(unsigned long)v.dataType);
   if(error)*error=nbError([NSString stringWithFormat:@"constant type %lu is not qualified",(unsigned long)v.dataType]);return nil;}
  constants.push_back({v.dataType,group?0:v.index,group?v.name.UTF8String:nullptr,v.data,bytes});
 }
 std::string text;
 for(const NmbConstant &c:constants) {
  char head[32];if(!c.name)snprintf(head,sizeof head,"#%llu",(unsigned long long)c.index);
  text+=text.empty()?"":" ";text+=c.name?c.name:head;snprintf(head,sizeof head,":%llu:",(unsigned long long)c.type);text+=head;
  for(uint64_t i=0;i<c.length;i++){snprintf(head,sizeof head,"%02x",((const uint8_t *)c.bytes)[i]);text+=head;}
 }
 // The compositor's map draw is the image draw with one destination and blend 36:
 // image_function0=1, has_image_0A=1, texture_function=1, dest_count=0. Both patches below
 // scope to that exact combination; capture it before either one changes a constant.
 bool mapImage=false,mapHasImage0A=false,mapTexture1=false,mapDestZero=false,mapBlend36=false;
 if([name isEqualToString:@"fixed_frag_lph_cph"]) {
  for(const NmbConstant &c:constants) {
   if(!c.name || !c.bytes || c.length<1)continue;
   const uint8_t v=*(const uint8_t *)c.bytes;
   if(!strcmp(c.name,"fc_image_function0") && v==1)mapImage=true;
   else if(!strcmp(c.name,"fc_has_image_0A") && v==1)mapHasImage0A=true;
   else if(!strcmp(c.name,"fc_texture_function") && v==1)mapTexture1=true;
   else if(!strcmp(c.name,"fc_dest_count") && v==0)mapDestZero=true;
   // The journal prints this constant in hex (`49:36`), so the value is 0x36 = 54, not 36.
   else if(!strcmp(c.name,"fc_blend_function") && v==54)mapBlend36=true;
  }
 }
 // SWEETMTL_DESTFIX=1: QuartzCore specialises the compositor's map draw with fc_dest_count=0
 // (one destination) while framebuffer fetch is on. The shader's has_dest_0 predicate is then
 // false and its framebuffer-fetch output is the +qnan "unused" colour, so the map draw stores
 // NaN (black) even though the sampled image is the map. Treat that one-destination case as
 // dest_count=1, the value the visible card pipeline carries.
 static int destFix=-1;
 if(destFix<0){const char *value=getenv("SWEETMTL_DESTFIX");destFix=value && *value && *value!='0';}
 if(destFix && mapImage && mapHasImage0A && mapTexture1 && mapDestZero) {
  static const uint8_t one=1;
  for(NmbConstant &c:constants)
   if(c.name && !strcmp(c.name,"fc_dest_count")){c.bytes=&one;c.length=1;}
  static std::atomic<uint64_t> destFixLogs;
  if(destFixLogs.fetch_add(1)<8)NBLOG(@"native-metal: destfix %@ fc_dest_count 0 -> 1",name);
 }
 // SWEETMTL_MAPBLEND=1: blend 0x36 (54) is the shader's "undefined" sentinel. The fragment IR
 // returns the source directly for it, so this is now only a probe: function 1 (source) should
 // produce the same colour through the normal blend switch and proves the switch is the path.
 static int mapBlend=-1;
 if(mapBlend<0){const char *value=getenv("SWEETMTL_MAPBLEND");mapBlend=value && *value && *value!='0';}
 if(mapBlend && mapImage && mapHasImage0A && mapTexture1 && mapDestZero && mapBlend36) {
  static const uint8_t source=1;
  for(NmbConstant &c:constants)
   if(c.name && !strcmp(c.name,"fc_blend_function")){c.bytes=&source;c.length=1;}
  static std::atomic<uint64_t> mapBlendLogs;
  if(mapBlendLogs.fetch_add(1)<8)NBLOG(@"native-metal: mapblend %@ fc_blend_function 54 -> 1",name);
 }
 const uint64_t functionBegan=nowUs();
 NmbFunction *handle=nmb_function_new_specialized(_handle,name.UTF8String,constants.data(),(uint32_t)constants.size());gTimeFunction.add(functionBegan);
 // One S line per specialization (int-155: every QuartzCore pipeline was made on its draw, and a refused generic function would leave its
 // generic pipeline unmade without a word): the function, its constants, the time, the refusal and QuartzCore's callers.
 if(!gJournalPath.empty()) {
  char head[96];snprintf(head,sizeof head,"S t=%llu us=%llu ok=%d name=",(unsigned long long)((functionBegan-gJournalBegan)/1000),
      (unsigned long long)(nowUs()-functionBegan),handle?1:0);
  journal(head+std::string(name.UTF8String?:"?")+" k="+text+(handle?std::string():" err="+std::string(lastError().UTF8String?:"?"))+" | "+quartzCoreCallers());
 }
 if(!handle){
  noteProblem([NSString stringWithFormat:@"specialized function %@: %@",name,lastError()]);
  if(error)*error=nbError([NSString stringWithFormat:@"specialized function: %@",lastError()]);return nil;
 }
 NBFunction *function=[NBFunction new];function.handle=handle;function.name=name;function.functionType=(MTLFunctionType)nmb_function_type(handle);
 function.constantsText=text;if(error)*error=nil;return (id<MTLFunction>)function;
}
- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values completionHandler:(void (^)(id<MTLFunction>,NSError *))handler {
 NSError *error=nil;id<MTLFunction> function=[self newFunctionWithName:name constantValues:values error:&error];
 handler(function,error);
}
// Legacy MTLPipelineLibrary API (iOS 10-12): VectorKit/MapKit still call it. The pipeline library is only a cache
// hint, so this is the sync variant; without it Maps aborts in ggl::MetalResourceManager.
- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values pipelineLibrary:(id)pipelineLibrary error:(NSError **)error {
 (void)pipelineLibrary;
 return [self newFunctionWithName:name constantValues:values error:error];
}
- (MTLLibraryType)type {return MTLLibraryTypeExecutable;}
// The descriptor's name and constants; its specialized name only labels Metal's function and its options ask for compile-time work the
// runtime does when the function is made.
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d error:(NSError **)error {
 if(!d.name){if(error)*error=nbError(@"a function name is required");return nil;}
 if(d.constantValues)return [self newFunctionWithName:d.name constantValues:d.constantValues error:error];
 id<MTLFunction> function=[self newFunctionWithName:d.name];
 if(!function){if(error)*error=nbError([NSString stringWithFormat:@"function %@: %@",d.name,lastError()]);return nil;}
 if(error)*error=nil;return function;
}
- (NSArray<NSString *> *)functionNames {
 NSMutableArray *names=[NSMutableArray array];
 for(uint32_t i=0,n=nmb_library_function_count(_handle);i<n;i++) {
  char name[256];nmb_library_function_name(_handle,i,name,sizeof name);[names addObject:[NSString stringWithUTF8String:name]];
 }
 return names;
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name {
 const uint64_t functionBegan=nowUs();
 NmbFunction *handle=name?nmb_function_new(_handle,name.UTF8String):nullptr;gTimeFunction.add(functionBegan);
 if(!handle)return nil;
 NBFunction *function=[NBFunction new];function.handle=handle;function.name=name;function.functionType=(MTLFunctionType)nmb_function_type(handle);
 return (id<MTLFunction>)function;
}
@end
@interface NBComputePipeline : NBObject
@property(nonatomic) NmbComputePipeline *handle;
@end
@implementation NBComputePipeline
- (void)dealloc {nmb_compute_pipeline_release(_handle);}
- (NSUInteger)maxTotalThreadsPerThreadgroup {return nmb_compute_pipeline_max_threads(_handle);}
- (NSUInteger)threadExecutionWidth {return nmb_compute_pipeline_execution_width(_handle);}
@end
@interface NBRenderPipeline : NBObject
@property(nonatomic) NmbRenderPipeline *handle;
// The descriptor as CA made it, kept for the draw-time diagnostic: the journal line alone cannot
// be tied to the pipeline object the compositor binds at the map draw.
@property(nonatomic, copy) NSString *vertexName;
@property(nonatomic, copy) NSString *fragmentName;
@property(nonatomic, copy) NSString *vertexConstants;
@property(nonatomic, copy) NSString *fragmentConstants;
@property(nonatomic, copy) NSString *vertexDescriptorText;
@property(nonatomic, copy) NSString *colorAttachmentText;
@end
@implementation NBRenderPipeline
- (void)dealloc {nmb_render_pipeline_release(_handle);}
// The threadgroup size a tile dispatch of this pipeline could use: the device's limit (no tile shaders are offered).
- (NSUInteger)maxTotalThreadsPerThreadgroup {
 uint64_t s[3]={};if(!nmb_device_max_threads_per_threadgroup(gDevice,s))return 0;
 return s[0];
}
@end
@interface NBSampler : NBObject
@property(nonatomic) NmbSampler *handle;
// The descriptor fields, kept so the draw-time diagnostic can name the sampler the shader uses.
@property(nonatomic) NSUInteger minFilter,magFilter,mipFilter,sAddress,tAddress,rAddress,borderColor,compareFunction;
@property(nonatomic) BOOL normalizedCoordinates;
@property(nonatomic) float lodMinClamp,lodMaxClamp;
@end
@implementation NBSampler
- (void)dealloc {nmb_sampler_release(_handle);}
- (NSUInteger)pixelFormat {return MTLPixelFormatInvalid;}   // SPI: a sampler built from a plain descriptor names no format
@end
@interface NBDepthStencil : NBObject
@property(nonatomic) NmbDepthStencil *handle;
@end
@implementation NBDepthStencil
- (void)dealloc {nmb_depth_stencil_release(_handle);}
@end

// ---- events and fences ----
@interface NBEvent : NBObject
@property(nonatomic) NmbEvent *handle;
@end
@implementation NBEvent
- (void)dealloc {nmb_event_release(_handle);}
@end
@interface NBSharedEvent : NBEvent
@end
static void notified(void *context,uint64_t value);
@implementation NBSharedEvent
- (uint64_t)signaledValue {return nmb_shared_event_value(self.handle);}
- (void)setSignaledValue:(uint64_t)value {nmb_shared_event_set_value(self.handle,value);}
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds {return nmb_shared_event_wait(self.handle,value,milliseconds);}
// The block runs on the listener's dispatch queue (Metal's contract); the bridge's listener thread only forwards it there.
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value block:(MTLSharedEventNotificationBlock)block {
 if(!block)return;
 dispatch_queue_t queue=listener.dispatchQueue?:dispatch_get_global_queue(QOS_CLASS_DEFAULT,0);
 NSArray *job=@[self,queue,[block copy]];
 if(!nmb_shared_event_notify(self.handle,value,notified,(__bridge_retained void *)job)) {
  (void)(__bridge_transfer NSArray *)(__bridge void *)job;
  NBLOG(@"native-metal: notifyListener refused: %@",lastError());
 }
}
// A handle for another process needs a kernel-backed event this bridge does not have yet: refused, never a handle that could not work.
- (MTLSharedEventHandle *)newSharedEventHandle {
 if(gMissing)gMissing("NBSharedEvent","newSharedEventHandle (cross-process)");
 return nil;
}
@end
static void notified(void *context,uint64_t value) {
 NSArray *job=(__bridge_transfer NSArray *)context;
 id<MTLSharedEvent> event=job[0];MTLSharedEventNotificationBlock block=job[2];
 dispatch_async(job[1],^{block(event,value);});
}
@interface NBFence : NBObject
@property(nonatomic) NmbFence *handle;
@end
@implementation NBFence
- (void)dealloc {nmb_fence_release(_handle);}
@end

// ---- command buffers and encoders ----
@interface NBQueue : NBObject
@property(nonatomic) NmbQueue *handle;
@property(atomic,strong) dispatch_queue_t completionQueue;   // SPI: where command buffers' handlers run (nil: the runtime's thread)
@end
@interface NBCommandBuffer : NBObject {
@public
 EncodedWork encodedWork;   // the command buffer's single encoder thread, not global counter deltas
 uint64_t createdUs;
}
@property(nonatomic) NmbCommandBuffer *handle;
@property(nonatomic,strong) NBQueue *queue;
@property(atomic,copy) NSString *encodeFailure;
@property(atomic) BOOL committed,failedLocally,finished;
// This command buffer rendered into the window server's display targets: after completion its
// output is what the display engine scans out, so a dump here separates draw from present.
@property(atomic) BOOL compositorWork;
@property(nonatomic) uint64_t committedUs;
@property(nonatomic) uint32_t commitIndex;
@property(nonatomic,strong) NSMutableArray *scheduledHandlers,*completedHandlers,*presentations;
@property(nonatomic,strong) NSMutableSet *surfaces;
// The drawables this command buffer was asked to present: probing them after completion says
// whether the surface the layer displays holds the frame, apart from any offscreen resolve.
@property(nonatomic,strong) NSMutableSet *drawables;
// The last surface a resolving store action wrote: a one-shot probe reads it back after
// GPU completion, so a black canvas says whether the drawable holds the render or not.
@property(nonatomic) IOSurfaceRef probeSurface;
// Runtime handles retain GPU storage, but only the Objective-C owner retains
// a no-copy deallocator, its memory owner and texture/heap ancestry.
@property(nonatomic,strong) NSMutableSet *resourceOwners;
@property(nonatomic,strong) dispatch_group_t handlers;
@property(nonatomic,strong) dispatch_group_t schedulingHandlers;
@property(nonatomic) BOOL schedulingDelivered;
- (void)refuse:(NSString *)what;
- (void)queuePresentation:(void (^)(void))block;
- (void)addDrawable:(id)drawable;
@end
// The app presents QuartzCore's drawable itself, immediately after commit, before the GPU has written the
// resolved surface; the window server then samples the previous (cleared) frame. Map each resolved surface to
// the command buffer that wrote it so a direct present can be deferred to that buffer's completion.
static std::mutex gSurfaceCommandLock;
static NSMapTable<NSNumber *,NBCommandBuffer *> *gSurfaceCommands;
static void registerSurfaceCommand(IOSurfaceRef surface,NBCommandBuffer *commandBuffer) {
 if(!surface)return;
 std::lock_guard<std::mutex> lock(gSurfaceCommandLock);
 if(!gSurfaceCommands)gSurfaceCommands=[NSMapTable strongToWeakObjectsMapTable];
 [gSurfaceCommands setObject:commandBuffer forKey:@(IOSurfaceGetID(surface))];
}
static NBCommandBuffer *surfaceCommand(uint32_t surface) {
 std::lock_guard<std::mutex> lock(gSurfaceCommandLock);
 return [gSurfaceCommands objectForKey:@(surface)];
}
static void unregisterSurfaceCommand(IOSurfaceRef surface,NBCommandBuffer *commandBuffer) {
 if(!surface)return;
 std::lock_guard<std::mutex> lock(gSurfaceCommandLock);
 NSNumber *key=@(IOSurfaceGetID(surface));
 if([gSurfaceCommands objectForKey:key]==commandBuffer)[gSurfaceCommands removeObjectForKey:key];
}
// The compositor's draw trace: the vertex buffer and fragment constants current at the draw. The
// compositor's own pipeline state is Apple's; the quad it feeds the shader is the only place the
// layer's placement is visible when the layer tree and the app disagree.
static NBBuffer *gCompositorVertexBuffer;
static NSUInteger gCompositorVertexOffset;
static NSUInteger gCompositorVertexBufferIndex;
// The compositor feeds its quads through setVertexBytes, not a buffer, so the buffer trace above
// stays empty. Keep the last vertex bytes (and the fragment textures current at the draw) so the
// trace shows the actual quad and the surface the shader samples.
static float gCompositorVertexBytes[64];
static NSUInteger gCompositorVertexBytesLength;
static NSUInteger gCompositorVertexBytesIndex;
static float gCompositorFragmentBytes[4]={0,0,0,0};
static NSUInteger gCompositorFragmentBytesLength;
// Inline fragment bytes are per index; CA may put the config and the uniforms there instead of
// in buffers, so keep a small table rather than only the last call.
static uint8_t gCompositorFragmentBytesTable[8][256];
static NSUInteger gCompositorFragmentBytesLengths[8];
static BOOL gCompositorFragmentBytesSet[8];
static NBSampler *gCompositorFragmentSamplers[16];
static NBTexture *gCompositorDrawTextures[8];
static void *gCompositorDrawPipeline;
static NSString *gCompositorDrawVertexName,*gCompositorDrawFragmentName;
static NSString *gCompositorDrawVertexConstants,*gCompositorDrawFragmentConstants;
static NSString *gCompositorDrawVertexDescriptor,*gCompositorDrawColorAttachments;
// The map draw's own quad: the last vertex buffer at one index is usually a transform, so keep
// every vertex-buffer binding and the index buffer current at the draw. The geometry dump reads
// them at the map draw, which is the only place the render server's placement is visible.
static NBBuffer *gCompositorVertexBuffers[8];
static NSUInteger gCompositorVertexOffsets[8];
// Fragment buffers are where CA keeps the config (index 0) and the uniforms (index 1) the image
// shader reads; the vertex-only trace above never showed them. Track the whole table so the map
// draw can log exactly what the fragment stage had bound.
static NBBuffer *gCompositorFragmentBuffers[8];
static NSUInteger gCompositorFragmentOffsets[8];
static BOOL gCompositorFragmentBufferSet[8];
static NBBuffer *gCompositorIndexBuffer;
static NSUInteger gCompositorIndexOffset,gCompositorIndexCount;
static MTLIndexType gCompositorIndexType;
static uint32_t gCompositorPassTarget;
static float gCompositorPassClear[4];
static NSUInteger gCompositorPassLoad,gCompositorPassStore;
static std::atomic<uint64_t> gCompositorGeometryDumps;
// SWEETMTL_MAPREADBACK=1: copy a patch of the map texture the compositor sampled back to the CPU
// after the GPU ran. The surface's CPU bytes hold the map; a black readback says the imported
// VkImage (or its shadow) is what the shader sees, while a map-coloured readback puts the fault
// in the fragment state instead.
static NmbBuffer *gMapReadbackBuffer;
static NBTexture *gMapReadbackTexture;
static BOOL gMapReadbackPending,gMapReadbackInFlight;
static std::atomic<uint64_t> gMapReadbacks;
// The map draw's own colour attachment: the pass clears it to (0,0,0,0), the fragment writes the
// map into it, and a later pass samples it. Reading it back after the map pass separates "the
// fragment wrote black" from "the display pass lost the colour". SWEETMTL_MAPBLIT=1 instead copies
// the bound map texture over that attachment with blits, bypassing the fragment shader. The copy
// runs at the end of every display-target pass: the compositor's card pass follows the map pass
// and can clear the surface again, so a single copy at the map pass does not survive. It covers
// rows 132..1460, leaving the status bar and the card's rows alone.
static NBTexture *gCompositorPassTexture;
static NBTexture *gCompositorPassTexture1;
static NBTexture *gCompositorMapTexture;
static uint32_t gCompositorPassTarget1;
static BOOL gCompositorPassMapDraw;
// Set when a pass uses a scissor that covers the whole map area; only those passes can wipe the
// map after the map draw, so only those get a restore. Card-only and status-bar-only passes do not.
static BOOL gCompositorPassFull;
static NmbBuffer *gCompositorPassProbeBuffer;
static NmbBuffer *gCompositorPassProbeBuffer1;
static std::atomic<uint64_t> gCompositorPassProbes;
static std::atomic<uint64_t> gCompositorPassProbes1;
static std::atomic<uint64_t> gCompositorMapRestores;
static NmbBuffer *gCompositorMapRestoreBuffer;
@interface NBEncoder : NBObject
@property(nonatomic) NmbEncoder *handle;
@property(nonatomic,strong) NBCommandBuffer *commandBuffer;
// This pass has a resolving store action: the probe logs its size, viewport and scissor.
@property(nonatomic) BOOL resolves;
// This pass renders into one of backboardd's display targets: log its geometry and sampled surfaces.
@property(nonatomic) BOOL compositor;
@end
static void waitForResource(id resource) {
 const uint64_t began=nowUs();
 NSArray *pending;@synchronized(gInFlight){pending=gInFlight.allObjects;}
 for(NBCommandBuffer *commandBuffer in pending) {
  int dependency=-1;
  if([resource isKindOfClass:[NBBuffer class]])dependency=nmb_command_buffer_uses_buffer(commandBuffer.handle,[(NBBuffer *)resource handle]);
  else if([resource isKindOfClass:[NBTexture class]])dependency=nmb_command_buffer_uses_texture(commandBuffer.handle,[(NBTexture *)resource handle]);
  gResourceChecks++;
  // An unknown result retains the old conservative wait. False means no matching storage
  // (or GPU work already completed), not a fabricated completion for a pending dependency.
  if(dependency!=0)[(id<MTLCommandBuffer>)commandBuffer waitUntilCompleted];else gResourceSkipped++;
 }
 gTimeResourceWait.add(began);
}
static bool compositorMapReadback(void) {
 static int enabled=-1;
 if(enabled<0){const char *value=getenv("SWEETMTL_MAPREADBACK");enabled=value && *value && *value!='0';}
 return enabled!=0;
}
static void issueCompositorMapReadback(NBCommandBuffer *commandBuffer) {
 if(!gMapReadbackTexture || !gMapReadbackTexture.surface || !commandBuffer.handle)return;
 if(commandBuffer.failedLocally || gMapReadbackInFlight || gMapReadbacks.load()>=4)return;
 if(!gMapReadbackBuffer)gMapReadbackBuffer=nmb_buffer_new(gDevice,64*64*4,MTLResourceStorageModeShared,nullptr);
 if(!gMapReadbackBuffer){NBLOG(@"native-metal: mapreadback buffer refused: %@",lastError());return;}
 NmbEncoder *blit=nmb_blit_encoder_new(commandBuffer.handle);
 if(!blit){NBLOG(@"native-metal: mapreadback encoder refused: %@",lastError());return;}
 IOSurfaceRef surface=gMapReadbackTexture.surface;
 const uint64_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface);
 const uint64_t w=MIN(width,(uint64_t)64),h=MIN(height,(uint64_t)64);
 const uint64_t origin[3]={(width-w)/2,(height-h)/2,0},extent[3]={w,h,1};
 const uint64_t row=w*4;
 // The same patch on the CPU: the surface the app wrote and the image the shader samples must
 // agree; when they do not, the import/copy is the fault and not the fragment state.
 const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(surface);
 const size_t cpuRow=IOSurfaceGetBytesPerRow(surface);
 if(base && cpuRow>=width*4) {
  sys_dcache_flush((void *)base,IOSurfaceGetAllocSize(surface));
  double cr=0,cg=0,cb=0;uint64_t cnz=0;
  for(uint64_t y=0;y<h;y++)for(uint64_t x=0;x<w;x++) {
   const uint8_t *q=base+(origin[1]+y)*cpuRow+(origin[0]+x)*4;
   cb+=q[0];cg+=q[1];cr+=q[2];
   if(q[0]+q[1]+q[2]>12)cnz++;
  }
  NBLOG(@"native-metal: mapreadback cpu %llux%llu at %llu,%llu mean %.1f %.1f %.1f nonzero %.1f%%",
        (unsigned long long)w,(unsigned long long)h,(unsigned long long)origin[0],(unsigned long long)origin[1],
        cr/(w*h),cg/(w*h),cb/(w*h),100.0*cnz/(w*h));
 }
 const bool ok=nmb_blit_texture_to_buffer(blit,gMapReadbackTexture.handle,0,0,origin,extent,gMapReadbackBuffer,0,row,row*h);
 if(!ok)NBLOG(@"native-metal: mapreadback refused: %@",lastError());
 nmb_encoder_end(blit);
 if(!ok)return;
 gMapReadbacks++;
 gMapReadbackInFlight=YES;
 NmbBuffer *buffer=gMapReadbackBuffer;
 const uint64_t pixels=w*h;
 NBLOG(@"native-metal: mapreadback encoded %llux%llu at %llu,%llu",(unsigned long long)w,(unsigned long long)h,
       (unsigned long long)origin[0],(unsigned long long)origin[1]);
 [(id<MTLCommandBuffer>)commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
  (void)cb;
  const uint8_t *p=(const uint8_t *)nmb_buffer_contents(buffer);
  if(!p){gMapReadbackInFlight=NO;NBLOG(@"native-metal: mapreadback no contents");return;}
  double r=0,g=0,b=0,a=0;uint64_t nonzero=0;
  for(uint64_t i=0;i<pixels;i++) {
   const uint8_t *q=p+i*4;
   b+=q[0];g+=q[1];r+=q[2];a+=q[3];
   if(q[0]+q[1]+q[2]>12)nonzero++;
  }
  gMapReadbackInFlight=NO;
  NBLOG(@"native-metal: mapreadback status %lu mean %.1f %.1f %.1f alpha %.1f nonzero %.1f%% first %u %u %u %u",
        (unsigned long)cb.status,r/pixels,g/pixels,b/pixels,a/pixels,100.0*nonzero/pixels,p[2],p[1],p[0],p[3]);
 }];
}
static bool compositorPassDiag(void) {
 static int enabled=-1;
 if(enabled<0){const char *value=getenv("SWEETMTL_PASSDIAG");enabled=value && *value && *value!='0';}
 return enabled!=0;
}
static bool compositorMapBlit(void) {
 static int enabled=-1;
 // The map restore is the normal path now; SWEETMTL_MAPBLIT=0 is the escape hatch.
 if(enabled<0){const char *value=getenv("SWEETMTL_MAPBLIT");enabled=!(value && *value && *value=='0');}
 return enabled!=0;
}
static bool compositorMapRestoreAll(void) {
 static int enabled=-1;
 // The default restores only after passes that can redraw the map area. MAPRESTORE=all restores
 // after every display pass, which is the per-pass behavior the first working build used.
 if(enabled<0){const char *value=getenv("SWEETMTL_MAPRESTORE");enabled=value && !strcmp(value,"all");}
 return enabled!=0;
}
// Called at the end of the pass that held the map draw. The pass target is an IOSurface-backed
// 1125x2436 texture (target 124/125 in the journal), so a blit can read it after the draw and a
// second blit can put the bound map texture back into it. Both are ordered inside the frame that
// owns the surface, before any later pass samples it.
static void issueCompositorPassProbe(NBCommandBuffer *commandBuffer) {
 if(!gCompositorPassTexture || !gCompositorPassTexture.surface || !commandBuffer.handle)return;
 if(commandBuffer.failedLocally)return;
 IOSurfaceRef surface=gCompositorPassTexture.surface;
 const uint64_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface);
 if(!width || !height || width>4096 || height>4096)return;
 const uint64_t pixels=width*height,row=width*4,bytes=row*height;
 if(!gCompositorPassProbeBuffer)gCompositorPassProbeBuffer=nmb_buffer_new(gDevice,bytes,MTLResourceStorageModeShared,nullptr);
 if(!gCompositorPassProbeBuffer){NBLOG(@"native-metal: passdiag buffer refused: %@",lastError());return;}
 NmbEncoder *blit=nmb_blit_encoder_new(commandBuffer.handle);
 if(!blit){NBLOG(@"native-metal: passdiag encoder refused: %@",lastError());return;}
 const uint64_t origin[3]={0,0,0},extent[3]={width,height,1};
 const bool diag=compositorPassDiag() && gCompositorPassProbes.load()<1;
 bool read=false,read1=false;
 if(diag) {
  read=nmb_blit_texture_to_buffer(blit,gCompositorPassTexture.handle,0,0,origin,extent,
      gCompositorPassProbeBuffer,0,row,bytes);
  if(read)gCompositorPassProbes++;
  else NBLOG(@"native-metal: passdiag read refused: %@",lastError());
 }
 // The map pipeline declares two attachments; the pass log only tracked attachment 0. Read a
 // 64x64 centre patch of attachment 1 when it exists, so a blue color1 with a black color0
 // points at output routing instead of the texture sample.
 NBTexture *texture1=gCompositorPassTexture1;
 if(diag && texture1 && texture1.surface && gCompositorPassProbes1.load()<1) {
  NmbTextureDescriptor td={};nmb_texture_describe(texture1.handle,&td);
  const uint64_t width1=IOSurfaceGetWidth(texture1.surface),height1=IOSurfaceGetHeight(texture1.surface);
  if(td.format==80 && width1==width && height1==height) {
   const uint64_t side=64,row1=side*4,bytes1=row1*side;
   if(!gCompositorPassProbeBuffer1)
    gCompositorPassProbeBuffer1=nmb_buffer_new(gDevice,bytes1,MTLResourceStorageModeShared,nullptr);
   if(gCompositorPassProbeBuffer1) {
    const uint64_t origin1[3]={(width-side)/2,(height-side)/2,0},extent1[3]={side,side,1};
    read1=nmb_blit_texture_to_buffer(blit,texture1.handle,0,0,origin1,extent1,
        gCompositorPassProbeBuffer1,0,row1,bytes1);
    if(read1)gCompositorPassProbes1++;
    else NBLOG(@"native-metal: passdiag1 read refused: %@",lastError());
   }
  }
 }
 nmb_encoder_end(blit);
 if(!read && !read1)return;
 NmbBuffer *buffer=gCompositorPassProbeBuffer,*buffer1=gCompositorPassProbeBuffer1;
 const uint32_t target=gCompositorPassTarget,target1=gCompositorPassTarget1;
 [(id<MTLCommandBuffer>)commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
  if(read) {
   const uint8_t *p=(const uint8_t *)nmb_buffer_contents(buffer);
   if(!p)NBLOG(@"native-metal: passdiag no contents");
   else {
    double r=0,g=0,b=0,a=0;uint64_t nonzero=0,n=0;
    for(uint64_t i=0;i<pixels;i+=97) {
     const uint8_t *q=p+i*4;
     b+=q[0];g+=q[1];r+=q[2];a+=q[3];
     if(q[0]+q[1]+q[2]>12)nonzero++;
     n++;
    }
    const uint8_t *center=p+(height/2)*row+(width/2)*4;
    const uint8_t *upper=p+(height/8)*row+(width/2)*4;
    NBLOG(@"native-metal: passdiag target %u status %lu mean %.1f %.1f %.1f alpha %.1f nonzero %.1f%% center %u %u %u %u upper %u %u %u %u",
          target,(unsigned long)cb.status,r/n,g/n,b/n,a/n,100.0*nonzero/n,
          center[2],center[1],center[0],center[3],upper[2],upper[1],upper[0],upper[3]);
    FILE *file=fopen("/var/local/pass-target.raw","wb");
    if(file){fwrite(p,1,pixels*4,file);fclose(file);}
   }
  }
  if(read1) {
   const uint8_t *p=(const uint8_t *)nmb_buffer_contents(buffer1);
   if(!p)NBLOG(@"native-metal: passdiag1 no contents");
   else {
    double r=0,g=0,b=0,a=0;uint64_t nonzero=0,n=0;
    for(uint64_t i=0;i<64*64;i++) {
     const uint8_t *q=p+i*4;
     b+=q[0];g+=q[1];r+=q[2];a+=q[3];
     if(q[0]+q[1]+q[2]>12)nonzero++;
     n++;
    }
    const uint8_t *center=p+(32*64+32)*4;
    NBLOG(@"native-metal: passdiag1 target %u status %lu mean %.1f %.1f %.1f alpha %.1f nonzero %.1f%% center %u %u %u %u",
          target1,(unsigned long)cb.status,r/n,g/n,b/n,a/n,100.0*nonzero/n,
          center[2],center[1],center[0],center[3]);
    FILE *file=fopen("/var/local/pass-target1.raw","wb");
    if(file){fwrite(p,1,64*64*4,file);fclose(file);}
   }
  }
 }];
}
// Re-apply the last map texture after the passes that can redraw the map area. The map pass can be
// followed by a pass that redraws the full map area before drawing the card; a copy that only runs
// at the end of the map pass is wiped. Restore after the map pass or any pass that set a full-area
// scissor, and never after a card-only or status-bar-only pass. Rows 0..131 are never copied, so the
// status bar overlay is always preserved; the copy stops at 1461 so the card is preserved.
static void issueCompositorMapRestore(NBCommandBuffer *commandBuffer) {
 if(!compositorMapBlit())return;
 if(!commandBuffer.handle || commandBuffer.failedLocally)return;
 if(!gCompositorMapTexture || !gCompositorMapTexture.surface)return;
 if(!gCompositorPassTexture || !gCompositorPassTexture.surface)return;
 IOSurfaceRef source=gCompositorMapTexture.surface;
 IOSurfaceRef target=gCompositorPassTexture.surface;
 if(!isDisplaySurface(target))return;
 const uint64_t width=IOSurfaceGetWidth(target),height=IOSurfaceGetHeight(target);
 if(width!=1125 || height!=2436)return;
 if(IOSurfaceGetWidth(source)!=width || IOSurfaceGetHeight(source)!=height)return;
 const uint64_t mapTop=132,mapBottom=MIN(height,(uint64_t)1461);
 if(mapBottom<=mapTop)return;
 const uint64_t copyHeight=mapBottom-mapTop;
 const uint64_t row=width*4,bytes=row*copyHeight;
 if(!gCompositorMapRestoreBuffer)
  gCompositorMapRestoreBuffer=nmb_buffer_new(gDevice,bytes,MTLResourceStorageModeShared,nullptr);
 if(!gCompositorMapRestoreBuffer){NBLOG(@"native-metal: maprestore buffer refused: %@",lastError());return;}
 NmbEncoder *blit=nmb_blit_encoder_new(commandBuffer.handle);
 if(!blit){NBLOG(@"native-metal: maprestore encoder refused: %@",lastError());return;}
 const uint64_t origin[3]={0,mapTop,0},extent[3]={width,copyHeight,1};
 bool ok=nmb_blit_texture_to_buffer(blit,gCompositorMapTexture.handle,0,0,origin,extent,
     gCompositorMapRestoreBuffer,0,row,bytes);
 if(ok)ok=nmb_blit_buffer_to_texture(blit,gCompositorMapRestoreBuffer,0,row,bytes,extent,
     gCompositorPassTexture.handle,0,0,origin);
 nmb_encoder_end(blit);
 const uint64_t n=gCompositorMapRestores++;
 if(n<24) {
  const uint32_t sourceID=IOSurfaceGetID(source);
  NBLOG(@"native-metal: maprestore %s texture %u -> target %u %llux%llu top %llu load %lu store %lu clear %.3f %.3f %.3f %.3f",
        ok?"copied":"refused",sourceID,gCompositorPassTarget,
        (unsigned long long)width,(unsigned long long)copyHeight,(unsigned long long)mapTop,
        (unsigned long)gCompositorPassLoad,(unsigned long)gCompositorPassStore,
        gCompositorPassClear[0],gCompositorPassClear[1],gCompositorPassClear[2],gCompositorPassClear[3]);
 }
}
@implementation NBEncoder
- (void)dealloc {if(_handle)nmb_encoder_discard(_handle);}
- (bool)check:(bool)ok what:(const char *)what {
 if(!ok)[_commandBuffer refuse:[NSString stringWithFormat:@"%s: %@",what,lastError()]];
 return ok;
}
- (void)endEncoding {
 NmbEncoder *handle=_handle;_handle=nullptr;
 if(!handle){[_commandBuffer refuse:@"endEncoding twice"];return;}
 [self check:nmb_encoder_end(handle) what:"endEncoding"];
 // The map texture is sampled by this pass; copy it on the same command buffer so the readback is
 // ordered after the draw and still inside the frame that owns the surface.
 if(self.compositor && gMapReadbackPending) {
  gMapReadbackPending=NO;
  issueCompositorMapReadback(_commandBuffer);
 }
 const bool mapPass=self.compositor && gCompositorPassMapDraw;
 if(self.compositor && gCompositorPassMapDraw) {
  gCompositorPassMapDraw=NO;
  issueCompositorPassProbe(_commandBuffer);
 }
 // Restore after the map pass and after any pass that set a full-area scissor: those are the
 // passes that can redraw the map area. Card-only and status-bar-only passes are skipped, so
 // their content is not replaced by the map texture.
 const bool fullPass=self.compositor && gCompositorPassFull;
 const bool clearPass=self.compositor && gCompositorPassLoad==2;
 if(mapPass || fullPass || clearPass || (self.compositor && compositorMapRestoreAll()))
  issueCompositorMapRestore(_commandBuffer);
 if(self.compositor) gCompositorPassFull=NO;
}
- (void)insertDebugSignpost:(NSString *)s {(void)s;}
- (void)pushDebugGroup:(NSString *)s {(void)s;}
- (void)popDebugGroup {}
// Stage 0 compute, 1 vertex, 2 fragment (the bridge's numbering).
- (void)buffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset index:(NSUInteger)index stage:(uint32_t)stage {
 if(buffer && ![(id)buffer isKindOfClass:[NBBuffer class]]){[_commandBuffer refuse:@"foreign buffer"];return;}
 if(buffer)[_commandBuffer.resourceOwners addObject:buffer];
 if(self.compositor && stage==1 && [buffer isKindOfClass:[NBBuffer class]]) {
  gCompositorVertexBuffer=(NBBuffer *)buffer;
  gCompositorVertexOffset=offset;
  gCompositorVertexBufferIndex=index;
  if(index<8) {
   gCompositorVertexBuffers[index]=(NBBuffer *)buffer;
   gCompositorVertexOffsets[index]=offset;
  }
 }
 if(self.compositor && stage==2 && index<8) {
  gCompositorFragmentBuffers[index]=[buffer isKindOfClass:[NBBuffer class]]?(NBBuffer *)buffer:nil;
  gCompositorFragmentOffsets[index]=offset;
  gCompositorFragmentBufferSet[index]=buffer!=nil;
  gCompositorFragmentBytesSet[index]=NO;
 }
 [self check:nmb_encoder_set_buffer(_handle,stage,buffer?[(NBBuffer *)buffer handle]:nullptr,offset,(uint32_t)index) what:"setBuffer"];
}
- (void)texture:(id<MTLTexture>)texture index:(NSUInteger)index stage:(uint32_t)stage {
 if(texture && ![(id)texture isKindOfClass:[NBTexture class]]){[_commandBuffer refuse:@"foreign texture"];return;}
 if(texture)[_commandBuffer.resourceOwners addObject:texture];
 if(texture && [(NBTexture *)texture surface])[_commandBuffer.surfaces addObject:texture];
 if(self.compositor && stage==2 && index<8)
  gCompositorDrawTextures[index]=[(id)texture isKindOfClass:[NBTexture class]]?(NBTexture *)texture:nil;
 [self check:nmb_encoder_set_texture(_handle,stage,texture?[(NBTexture *)texture handle]:nullptr,(uint32_t)index) what:"setTexture"];
}
- (void)sampler:(id<MTLSamplerState>)sampler index:(NSUInteger)index stage:(uint32_t)stage {
 if(sampler && ![(id)sampler isKindOfClass:[NBSampler class]]){[_commandBuffer refuse:@"foreign sampler"];return;}
 if(self.compositor && stage==2 && index<16)
  gCompositorFragmentSamplers[index]=[sampler isKindOfClass:[NBSampler class]]?(NBSampler *)sampler:nil;
 [self check:nmb_encoder_set_sampler(_handle,stage,sampler?[(NBSampler *)sampler handle]:nullptr,(uint32_t)index) what:"setSamplerState"];
}
- (void)bytes:(const void *)bytes length:(NSUInteger)length index:(NSUInteger)index stage:(uint32_t)stage {
 if(self.compositor && stage==1) {
  gCompositorVertexBytesLength=length;
  gCompositorVertexBytesIndex=index;
  memset(gCompositorVertexBytes,0,sizeof(gCompositorVertexBytes));
  if(bytes)memcpy(gCompositorVertexBytes,bytes,MIN(length,sizeof(gCompositorVertexBytes)));
 }
 if(self.compositor && stage==2) {
  gCompositorFragmentBytesLength=length;
  memset(gCompositorFragmentBytes,0,sizeof(gCompositorFragmentBytes));
  if(bytes)memcpy(gCompositorFragmentBytes,bytes,MIN(length,sizeof(gCompositorFragmentBytes)));
  if(index<8) {
   gCompositorFragmentBytesLengths[index]=MIN(length,sizeof(gCompositorFragmentBytesTable[index]));
   memset(gCompositorFragmentBytesTable[index],0,sizeof(gCompositorFragmentBytesTable[index]));
   if(bytes)memcpy(gCompositorFragmentBytesTable[index],bytes,gCompositorFragmentBytesLengths[index]);
   gCompositorFragmentBytesSet[index]=YES;
   gCompositorFragmentBuffers[index]=nil;
   gCompositorFragmentBufferSet[index]=NO;
  }
 }
 [self check:nmb_encoder_set_bytes(_handle,stage,bytes,length,(uint32_t)index) what:"setBytes"];
}
- (void)fence:(id<MTLFence>)fence stages:(uint64_t)stages update:(bool)update {
 if(![(id)fence isKindOfClass:[NBFence class]]){[_commandBuffer refuse:@"foreign fence"];return;}
 NmbFence *handle=[(NBFence *)fence handle];
 [self check:update?nmb_encoder_update_fence(_handle,handle,stages):nmb_encoder_wait_fence(_handle,handle,stages) what:update?"updateFence":"waitForFence"];
}
- (void)updateFence:(id<MTLFence>)fence {[self fence:fence stages:0 update:true];}
- (void)waitForFence:(id<MTLFence>)fence {[self fence:fence stages:0 update:false];}
- (void)offset:(NSUInteger)offset index:(NSUInteger)index stage:(uint32_t)stage {
 // setVertexBufferOffset:/setFragmentBufferOffset: move the binding the app already made, so
 // without tracking them the dump below reports the previous draw's offset and invents a
 // buffer-index mismatch. Record the offset at the index the call names.
 if(self.compositor && index<8) {
  if(stage==1)gCompositorVertexOffsets[index]=offset;
  if(stage==2)gCompositorFragmentOffsets[index]=offset;
 }
 [self check:nmb_encoder_set_buffer_offset(_handle,stage,offset,(uint32_t)index) what:"setBufferOffset"];
}
@end

@interface NBComputeEncoder : NBEncoder
@end
@implementation NBComputeEncoder
- (MTLDispatchType)dispatchType {return MTLDispatchTypeSerial;}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
 if(![(id)state isKindOfClass:[NBComputePipeline class]]){[self.commandBuffer refuse:@"foreign compute pipeline"];return;}
 [self check:nmb_compute_set_pipeline(self.handle,[(NBComputePipeline *)state handle]) what:"setComputePipelineState"];
}
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {[self buffer:b offset:o index:i stage:0];}
- (void)setBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {[self offset:o index:i stage:0];}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained [])b offsets:(const NSUInteger [])o withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self buffer:b[k] offset:o[k] index:r.location+k stage:0];
}
- (void)setBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {[self bytes:p length:n index:i stage:0];}
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {[self texture:t index:i stage:0];}
- (void)setTextures:(const id<MTLTexture> __unsafe_unretained [])t withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self texture:t[k] index:r.location+k stage:0];
}
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {[self sampler:s index:i stage:0];}
- (void)setThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i {
 [self check:nmb_compute_set_threadgroup_memory(self.handle,(uint32_t)n,(uint32_t)i) what:"setThreadgroupMemoryLength"];
}
- (void)dispatch:(MTLSize)size group:(MTLSize)group threads:(bool)threads {
 gDispatches++;self.commandBuffer->encodedWork.dispatches++;
 const uint64_t s[3]={size.width,size.height,size.depth},g[3]={group.width,group.height,group.depth};
 [self check:nmb_compute_dispatch(self.handle,s,g,threads) what:"dispatch"];
}
- (void)dispatchThreads:(MTLSize)t threadsPerThreadgroup:(MTLSize)g {[self dispatch:t group:g threads:true];}
- (void)dispatchThreadgroups:(MTLSize)t threadsPerThreadgroup:(MTLSize)g {[self dispatch:t group:g threads:false];}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u {(void)r;(void)u;}
- (void)memoryBarrierWithScope:(MTLBarrierScope)s {(void)s;}
@end

@interface NBRenderEncoder : NBEncoder
@end
// SWEETMTL_COMPOSITOR=1: the window server's own render passes, with the viewport, scissor and
// sampled surfaces at the draws. This is the geometry the display actually gets, independent of
// the app-side layer tree.
static bool compositorLogging(void) {
 static int enabled=-1;
 if(enabled<0){const char *value=getenv("SWEETMTL_COMPOSITOR");enabled=value && *value && *value!='0';}
 return enabled!=0;
}
static std::atomic<uint64_t> gCompositorViewportLogs,gCompositorScissorLogs,gCompositorTextureLogs,gCompositorDrawLogs,gCompositorPassLogs,gCompositorTraceLogs;
// The generic counters above are spent by SpringBoard's first frames. These wait for the first
// full-size app drawable import, then log the compositor work that actually samples the map.
static std::atomic<bool> gCompositorMapsImported;
static std::atomic<uint64_t> gCompositorMapsDrawLogs;
static MTLScissorRect gCompositorLastScissor;
static MTLViewport gCompositorLastViewport;
// The first frames after the import are the background; the map arrives seconds later. Log the
// first 64 draws, then sample at most one every 50 ms so later frames are represented without
// flooding the log.
static std::atomic<uint64_t> gCompositorDrawsSeen;
static std::atomic<uint64_t> gCompositorSampleUs;
static bool sampleCompositorDraw(void) {
 const uint64_t n=gCompositorDrawsSeen.fetch_add(1);
 if(n<64)return true;
 if(gCompositorTraceLogs.load()>=320)return false;
 const uint64_t now=nowUs();
 uint64_t last=gCompositorSampleUs.load();
 if(now-last<50000ULL)return false;
 if(!gCompositorSampleUs.compare_exchange_strong(last,now))return false;
 return true;
}
static uint32_t compositorTextureID(NBTexture *texture) {
 if(!texture || !texture.surface)return 0;
 return IOSurfaceGetID(texture.surface);
}
// The compositor draws the gray VKMapView backdrop before the map. Only spend the geometry dump
// budget on a warm, map-like surface: the backdrop's mean is about 47/45/43, the map's is >100
// in red. A channel-sampled mean is enough and matches the import/probe lines.
//
// This runs for every bound texture of every compositor draw, and surfaceMean flushes the whole
// allocation, so the classification is cached per IOSurfaceID and refreshed at most once per
// second. The layer is redrawn at display rate; a one-second stale answer only delays the dump
// budget or a restore that follows.
struct SurfaceMapCacheEntry {uint32_t id; uint64_t timeUs; bool map;};
static const unsigned kSurfaceMapCacheEntries=16;
static SurfaceMapCacheEntry gSurfaceMapCache[kSurfaceMapCacheEntries];
static std::mutex gSurfaceMapCacheLock;
static bool surfaceLooksLikeMap(IOSurfaceRef surface) {
 if(!surface)return false;
 const uint32_t id=IOSurfaceGetID(surface);
 const uint64_t now=nowUs();
 {
  std::lock_guard<std::mutex> lock(gSurfaceMapCacheLock);
  for(unsigned i=0;i<kSurfaceMapCacheEntries;i++)
   if(gSurfaceMapCache[i].id==id && now-gSurfaceMapCache[i].timeUs<1000000ULL)
    return gSurfaceMapCache[i].map;
 }
 double mean[3]={-1,-1,-1};
 if(!surfaceMean(surface,mean))return false; // no cache: the surface may not be ready yet
 const bool map=mean[0]>80.0;
 {
  std::lock_guard<std::mutex> lock(gSurfaceMapCacheLock);
  unsigned slot=0;
  for(unsigned i=0;i<kSurfaceMapCacheEntries;i++) {
   if(gSurfaceMapCache[i].id==id || !gSurfaceMapCache[i].id){slot=i;break;}
   if(gSurfaceMapCache[i].timeUs<gSurfaceMapCache[slot].timeUs)slot=i;
  }
  gSurfaceMapCache[slot]={id,now,map};
 }
 return map;
}
// SWEETMTL_COMPOSITOR_ONLYMAP=1 encodes only the compositor draws that bind a map-like texture.
// The pass is forced to clear, so the display target shows exactly the map quad: full-screen if
// the render server has the layer at 375x812, the 132-px strip if its copy is still 44 pt.
static bool compositorOnlyMap(void) {
 static int enabled=-1;
 if(enabled<0){const char *value=getenv("SWEETMTL_COMPOSITOR_ONLYMAP");enabled=value && *value && *value!='0';}
 return enabled!=0;
}
// The earlier "buffer index mismatch" came from untracked setVertexBufferOffset: the app moves a
// shared buffer's binding after the card draw, and the trace reported the previous offset. The
// map draw's own bindings are now recorded by SWEETMTL_MAPDIAG, so no rebind is attempted here.
static bool compositorMapTextureBound(void) {
 for(unsigned i=0;i<8;i++) {
  NBTexture *candidate=gCompositorDrawTextures[i];
  if(candidate && candidate.surface) {
   IOSurfaceRef surface=candidate.surface;
   if(IOSurfaceGetWidth(surface)==1125 && IOSurfaceGetHeight(surface)==2436 &&
      surfaceLooksLikeMap(surface))return true;
  }
 }
 return false;
}
// The map draw's scissor is full-screen, so the strip has to come from the quad or from a later
// draw. Dump the index buffer and every vertex-buffer binding current at the map draw, plus the
// sampled map surface itself: the quad, the transform and the exact frame the compositor read.
// The files must already exist and be writable by backboardd.
static void dumpCompositorMapGeometry(NBTexture *texture,unsigned slot) {
 const char *env=getenv("SWEETMTL_COMPDUMP");
 if(!env || !*env || *env=='0')return;
 if(!texture || !texture.surface)return;
 if(gCompositorGeometryDumps.fetch_add(1)>=4)return;
 IOSurfaceRef surface=texture.surface;
 const size_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface),row=IOSurfaceGetBytesPerRow(surface);
 const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(surface);
 if(!base || row<width*4)return;
 sys_dcache_flush((void *)base,IOSurfaceGetAllocSize(surface));
 FILE *map=fopen("/var/local/compositor-map.raw","wb");
 size_t mapWrote=0;const size_t mapBytes=row*height;
 if(map){mapWrote=fwrite(base,1,mapBytes,map);fclose(map);}
 // The index buffer: six indices for a quad, twelve for two quads. Log the values because the
 // vertex buffer alone does not say which vertices the draw actually uses.
 NSUInteger indexBytes=0,indexCount=0;
 if(gCompositorIndexBuffer) {
  const uint8_t *p=(const uint8_t *)[gCompositorIndexBuffer contents];
  const NSUInteger length=[gCompositorIndexBuffer length];
  if(p && gCompositorIndexOffset<length) {
   indexBytes=MIN(length-gCompositorIndexOffset,(NSUInteger)4096);
   indexCount=MIN(gCompositorIndexCount,(NSUInteger)12);
   FILE *file=fopen("/var/local/compositor-ib.raw","wb");
   if(file){fwrite(p+gCompositorIndexOffset,1,indexBytes,file);fclose(file);}
   const bool wide=gCompositorIndexType==MTLIndexTypeUInt32;
   NBLOG(@"native-metal: compositor map index type %lu count %lu off %lu bytes %lu dump %s",
         (unsigned long)gCompositorIndexType,(unsigned long)gCompositorIndexCount,
         (unsigned long)gCompositorIndexOffset,(unsigned long)indexBytes,
         indexBytes?"/var/local/compositor-ib.raw":"none");
   NSMutableString *values=[NSMutableString string];
   for(NSUInteger i=0;i<indexCount;i++) {
    const NSUInteger at=i*(wide?4:2);
    if(at+(wide?4:2)>indexBytes)break;
    const uint32_t value=wide?*(const uint32_t *)(p+gCompositorIndexOffset+at):*(const uint16_t *)(p+gCompositorIndexOffset+at);
    [values appendFormat:@"%s%u",i?",":"",value];
   }
   NBLOG(@"native-metal: compositor map indices %@",values);
  }
 }
 NBLOG(@"native-metal: compositor map geometry slot %u id %u pass target %u clear %.3f %.3f %.3f %.3f load %lu store %lu map %zu/%zu",
       slot,IOSurfaceGetID(surface),gCompositorPassTarget,gCompositorPassClear[0],gCompositorPassClear[1],
       gCompositorPassClear[2],gCompositorPassClear[3],(unsigned long)gCompositorPassLoad,
       (unsigned long)gCompositorPassStore,mapWrote,mapBytes);
 for(unsigned i=0;i<8;i++) {
  NBBuffer *buffer=gCompositorVertexBuffers[i];
  if(!buffer)continue;
  const uint8_t *p=(const uint8_t *)[buffer contents];
  const NSUInteger length=[buffer length],offset=gCompositorVertexOffsets[i];
  if(!p || offset>=length)continue;
  const NSUInteger bytes=MIN(length-offset,(NSUInteger)4096);
  char path[64];snprintf(path,sizeof path,"/var/local/compositor-vb%u.raw",i);
  FILE *file=fopen(path,"wb");
  size_t wrote=0;if(file){wrote=fwrite(p+offset,1,bytes,file);fclose(file);}
  float f[8]={0};memcpy(f,p+offset,MIN(bytes,sizeof(f)));
  NBLOG(@"native-metal: compositor map vertex buffer %u off %lu len %lu first %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f dump %zu/%lu",
        i,(unsigned long)offset,(unsigned long)length,f[0],f[1],f[2],f[3],f[4],f[5],f[6],f[7],
        wrote,(unsigned long)bytes);
 }
}
static NSString *compositorFloats(const uint8_t *p,NSUInteger n) {
 NSMutableString *text=[NSMutableString string];
 const NSUInteger count=MIN(n/4,(NSUInteger)48);
 for(NSUInteger i=0;i<count;i++) {
  float value=0;memcpy(&value,p+i*4,sizeof value);
  [text appendFormat:@"%s%.3f",i?" ":"",value];
 }
 return text;
}
// SWEETMTL_MAPDIAG=1: what the draw actually has bound. The vertex trace proves one binding but
// not which index the pipeline reads; these tables name every index, the fragment config (buffer
// 0), the uniforms (buffer 1), the sampler, the texture slots and the index buffer, so a black map
// is explained by the state the GPU saw rather than by a guess about the geometry.
static void logCompositorMapDiag(NBTexture *texture,unsigned slot) {
 (void)texture;
 const char *env=getenv("SWEETMTL_MAPDIAG");
 if(!env || !*env || *env=='0')return;
 static std::atomic<uint64_t> logs;
 if(logs.fetch_add(1)>=12)return;
 NBLOG(@"native-metal: mapdiag pipeline %p slot %u v %@ [%@] vd %@ c %@ f %@ [%@]",
       gCompositorDrawPipeline,slot,gCompositorDrawVertexName?:@"-",gCompositorDrawVertexConstants?:@"-",
       gCompositorDrawVertexDescriptor?:@"-",gCompositorDrawColorAttachments?:@"-",
       gCompositorDrawFragmentName?:@"-",gCompositorDrawFragmentConstants?:@"-");
 for(unsigned i=0;i<8;i++) {
  NBBuffer *buffer=gCompositorFragmentBuffers[i];
  if(!buffer)continue;
  const uint8_t *p=(const uint8_t *)[buffer contents];
  const NSUInteger length=[buffer length],offset=gCompositorFragmentOffsets[i];
  if(!p || offset>=length) {
   NBLOG(@"native-metal: mapdiag frag buffer %u %p off %lu len %lu unreadable",i,(void *)buffer,
         (unsigned long)offset,(unsigned long)length);
   continue;
  }
  const NSUInteger bytes=MIN(length-offset,(NSUInteger)192);
  NBLOG(@"native-metal: mapdiag frag buffer %u %p off %lu len %lu floats %@",i,(void *)buffer,
        (unsigned long)offset,(unsigned long)length,compositorFloats(p+offset,bytes));
 }
 for(unsigned i=0;i<8;i++) {
  if(!gCompositorFragmentBytesSet[i])continue;
  const NSUInteger length=gCompositorFragmentBytesLengths[i];
  NBLOG(@"native-metal: mapdiag frag bytes %u len %lu floats %@",i,(unsigned long)length,
        compositorFloats(gCompositorFragmentBytesTable[i],length));
 }
 for(unsigned i=0;i<16;i++) {
  NBSampler *sampler=gCompositorFragmentSamplers[i];
  if(!sampler)continue;
  NBLOG(@"native-metal: mapdiag frag sampler %u %p min %lu mag %lu mip %lu s %lu t %lu r %lu border %lu norm %d cmp %lu lod %.3f..%.3f",
        i,(void *)sampler,(unsigned long)sampler.minFilter,(unsigned long)sampler.magFilter,
        (unsigned long)sampler.mipFilter,(unsigned long)sampler.sAddress,(unsigned long)sampler.tAddress,
        (unsigned long)sampler.rAddress,(unsigned long)sampler.borderColor,sampler.normalizedCoordinates,
        (unsigned long)sampler.compareFunction,sampler.lodMinClamp,sampler.lodMaxClamp);
 }
 for(unsigned i=0;i<8;i++) {
  NBTexture *candidate=gCompositorDrawTextures[i];
  if(!candidate)continue;
  IOSurfaceRef surface=candidate.surface;
  NBLOG(@"native-metal: mapdiag frag texture %u id %u %zux%zu format %lu usage %llu surface %d",i,
        surface?IOSurfaceGetID(surface):0,surface?IOSurfaceGetWidth(surface):0,surface?IOSurfaceGetHeight(surface):0,
        (unsigned long)candidate.descriptor.format,(unsigned long long)candidate.descriptor.usage,surface!=nil);
 }
 // The vertex descriptor reads index 1, so 192 bytes cover four 48-byte vertices; the other
 // indices are the matrices. The offset is the tracked setVertexBuffer/setVertexBufferOffset
 // value, which is the state the runtime was given, not the last call of any index.
 for(unsigned i=0;i<8;i++) {
  NBBuffer *buffer=gCompositorVertexBuffers[i];
  if(!buffer)continue;
  const uint8_t *p=(const uint8_t *)[buffer contents];
  const NSUInteger length=[buffer length],offset=gCompositorVertexOffsets[i];
  if(!p || offset>=length)continue;
  const NSUInteger bytes=MIN(length-offset,i==1?(NSUInteger)192:(NSUInteger)64);
  NBLOG(@"native-metal: mapdiag vert buffer %u %p off %lu len %lu floats %@",i,(void *)buffer,
        (unsigned long)offset,(unsigned long)length,compositorFloats(p+offset,bytes));
 }
 if(gCompositorIndexBuffer) {
  const uint8_t *p=(const uint8_t *)[gCompositorIndexBuffer contents];
  const NSUInteger length=[gCompositorIndexBuffer length],offset=gCompositorIndexOffset;
  if(p && offset<length) {
   const bool wide=gCompositorIndexType==MTLIndexTypeUInt32;
   const NSUInteger stride=wide?4:2,count=MIN(gCompositorIndexCount,(NSUInteger)12);
   NSMutableString *values=[NSMutableString string];
   for(NSUInteger i=0;i<count;i++) {
    const NSUInteger at=offset+i*stride;
    if(at+stride>length)break;
    const uint32_t value=wide?*(const uint32_t *)(p+at):*(const uint16_t *)(p+at);
    [values appendFormat:@"%s%u",i?",":"",value];
   }
   NBLOG(@"native-metal: mapdiag indices %lu type %lu count %lu off %lu values %@",
         (unsigned long)length,(unsigned long)gCompositorIndexType,(unsigned long)gCompositorIndexCount,
         (unsigned long)offset,values);
  }
 }
}
static void logCompositorTrace(const char *kind,unsigned long count,long baseVertex);
static void logCompositorMapsDraw(const char *kind,unsigned long count) {
 if(!compositorPassDiag() && !compositorMapBlit() && (!compositorLogging() || !gCompositorMapsImported.load()))return;
 NBTexture *bound=nil;unsigned slot=0;
 for(unsigned i=0;i<8 && !bound;i++) {
  NBTexture *candidate=gCompositorDrawTextures[i];
  if(candidate && candidate.surface) {
   IOSurfaceRef surface=candidate.surface;
   if(IOSurfaceGetWidth(surface)==1125 && IOSurfaceGetHeight(surface)==2436 &&
      surfaceLooksLikeMap(surface)){bound=candidate;slot=i;}
  }
 }
 const uint32_t texture=compositorTextureID(bound);
 if(!texture)return;
 gCompositorMapTexture=bound;
 gCompositorPassMapDraw=YES;
 if(compositorMapReadback() && gMapReadbacks.load()<4) {
  gMapReadbackTexture=bound;
  gMapReadbackPending=YES;
 }
 if(gCompositorMapsDrawLogs++<96) {
  const MTLScissorRect r=gCompositorLastScissor;
  const MTLViewport v=gCompositorLastViewport;
  NBLOG(@"native-metal: compositor maps draw %s %lu slot %u texture %u pass target %u attach1 %u load %lu store %lu clear %.3f %.3f %.3f %.3f off %lu scissor %llu,%llu %llux%llu viewport %.1f,%.1f %.1fx%.1f",
        kind,count,slot,texture,gCompositorPassTarget,gCompositorPassTarget1,gCompositorPassLoad,gCompositorPassStore,
        gCompositorPassClear[0],gCompositorPassClear[1],gCompositorPassClear[2],gCompositorPassClear[3],
        (unsigned long)gCompositorVertexOffset,
        (unsigned long long)r.x,(unsigned long long)r.y,
        (unsigned long long)r.width,(unsigned long long)r.height,v.originX,v.originY,v.width,v.height);
 }
 if(gCompositorGeometryDumps.load()<4)dumpCompositorMapGeometry(bound,slot);
 logCompositorMapDiag(bound,slot);
 // The map draw itself is usually not one of the sampled traces, so its quad is never logged.
 // SWEETMTL_MAPVERT=1 dumps the first 32 floats the vertex shader reads for the map draws.
 const char *mapVert=getenv("SWEETMTL_MAPVERT");
 if((mapVert && *mapVert && *mapVert!='0') || compositorOnlyMap()) {
  static std::atomic<uint64_t> mapVertLogs;
  if(mapVertLogs.fetch_add(1)<8)logCompositorTrace("map",count,0);
 }
}
// What the compositor's shader samples at the map draw: the app drawable if the layer's contents
// reached it, something else if the layer tree points elsewhere. The file is pre-created.
static void dumpCompositorSampled(void) {
 const char *env=getenv("SWEETMTL_COMPDUMP");
 if(!env || !*env || *env=='0')return;
 NBTexture *texture=nil;unsigned slot=0;
 for(unsigned i=0;i<4 && !texture;i++) {
  NBTexture *candidate=gCompositorDrawTextures[i];
  if(!candidate || !candidate.surface)continue;
  IOSurfaceRef surface=candidate.surface;
  if(IOSurfaceGetWidth(surface)==1125 && IOSurfaceGetHeight(surface)==2436){texture=candidate;slot=i;}
 }
 if(!texture)return;
 IOSurfaceRef surface=texture.surface;
 const size_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface),row=IOSurfaceGetBytesPerRow(surface);
 if(row<width*4)return;
 static std::atomic<uint64_t> dumps;
 static std::atomic<uint64_t> lastUs;
 if(dumps.load()>=8)return;
 const uint64_t now=nowUs();
 uint64_t last=lastUs.load();
 if(last && now-last<1000000ULL)return;
 if(!lastUs.compare_exchange_strong(last,now))return;
 const uint64_t n=dumps.fetch_add(1);
 const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(surface);
 if(!base)return;
 sys_dcache_flush((void *)base,IOSurfaceGetAllocSize(surface));
 uint64_t sum[3]={0},samples=0;
 for(size_t y=0;y<height;y+=8)for(size_t x=0;x<width;x+=8) {
  const uint8_t *p=base+y*row+x*4;
  sum[0]+=p[0];sum[1]+=p[1];sum[2]+=p[2];samples++;
 }
 const uint8_t *center=base+(height/2)*row+(width/2)*4;
 FILE *file=fopen("/var/local/compositor-sampled.raw","wb");
 size_t wrote=0;const size_t bytes=row*height;
 if(file){wrote=fwrite(base,1,bytes,file);fclose(file);}
 NBLOG(@"native-metal: compositor sampled n %llu slot %u id %u mean %.1f %.1f %.1f center %u,%u,%u dump %zu/%zu bytes",
       (unsigned long long)n,slot,IOSurfaceGetID(surface),sum[0]/(double)samples,sum[1]/(double)samples,sum[2]/(double)samples,
       center[0],center[1],center[2],wrote,bytes);
}
// The map draw's scissor is full-screen, so the strip has to come from the quad or from a later
// draw. Log the vertex data the compositor feeds the shader: v0..v3 are the first four vertices,
// eight floats each, which covers both the position+texcoord and position+color layouts. The
// compositor uses setVertexBytes, so fall back to the captured bytes when no buffer is bound.
static void logCompositorTrace(const char *kind,unsigned long count,long baseVertex) {
 const MTLScissorRect r=gCompositorLastScissor;
 NBBuffer *buffer=gCompositorVertexBuffer;
 const NSUInteger offset=gCompositorVertexOffset;
 float f[32];memset(f,0,sizeof(f));
 NSUInteger have=0;
 if(buffer) {
  const uint8_t *p=(const uint8_t *)[buffer contents];
  const NSUInteger length=[buffer length];
  if(p && offset<length) {
   NSUInteger bytes=length-offset;
   if(bytes>sizeof(f))bytes=sizeof(f);
   memcpy(f,p+offset,bytes);
   have=bytes/sizeof(float);
  }
 } else if(gCompositorVertexBytesLength) {
  NSUInteger bytes=gCompositorVertexBytesLength;
  if(bytes>sizeof(f))bytes=sizeof(f);
  memcpy(f,gCompositorVertexBytes,bytes);
  have=bytes/sizeof(float);
 }
 NBLOG(@"native-metal: compositor trace %s %lu base %ld vbo %p off %lu bidx %lu have %lu vb %lu@%lu tex %u,%u,%u,%u pipe %p frag %.3f %.3f %.3f %.3f scissor %llu,%llu %llux%llu",
       kind,count,baseVertex,(void *)buffer,(unsigned long)offset,(unsigned long)gCompositorVertexBufferIndex,(unsigned long)have,
       (unsigned long)gCompositorVertexBytesLength,(unsigned long)gCompositorVertexBytesIndex,
       compositorTextureID(gCompositorDrawTextures[0]),compositorTextureID(gCompositorDrawTextures[1]),
       compositorTextureID(gCompositorDrawTextures[2]),compositorTextureID(gCompositorDrawTextures[3]),
       gCompositorDrawPipeline,
       gCompositorFragmentBytes[0],gCompositorFragmentBytes[1],gCompositorFragmentBytes[2],gCompositorFragmentBytes[3],
       (unsigned long long)r.x,(unsigned long long)r.y,(unsigned long long)r.width,(unsigned long long)r.height);
 NBLOG(@"native-metal: compositor trace verts v0 %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f v1 %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f v2 %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f v3 %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f",
       f[0],f[1],f[2],f[3],f[4],f[5],f[6],f[7],
       f[8],f[9],f[10],f[11],f[12],f[13],f[14],f[15],
       f[16],f[17],f[18],f[19],f[20],f[21],f[22],f[23],
       f[24],f[25],f[26],f[27],f[28],f[29],f[30],f[31]);
 dumpCompositorSampled();
}
@implementation NBRenderEncoder
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state {
 if(![(id)state isKindOfClass:[NBRenderPipeline class]]){[self.commandBuffer refuse:@"foreign render pipeline"];return;}
 if(self.compositor) {
  NBRenderPipeline *pipeline=(NBRenderPipeline *)state;
  gCompositorDrawPipeline=[pipeline handle];
  gCompositorDrawVertexName=pipeline.vertexName;
  gCompositorDrawFragmentName=pipeline.fragmentName;
  gCompositorDrawVertexConstants=pipeline.vertexConstants;
  gCompositorDrawFragmentConstants=pipeline.fragmentConstants;
  gCompositorDrawVertexDescriptor=pipeline.vertexDescriptorText;
  gCompositorDrawColorAttachments=pipeline.colorAttachmentText;
 }
 [self check:nmb_render_set_pipeline(self.handle,[(NBRenderPipeline *)state handle]) what:"setRenderPipelineState"];
}
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {[self buffer:b offset:o index:i stage:1];}
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {[self buffer:b offset:o index:i stage:2];}
- (void)setVertexBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {[self offset:o index:i stage:1];}
- (void)setFragmentBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {[self offset:o index:i stage:2];}
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained [])b offsets:(const NSUInteger [])o withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self buffer:b[k] offset:o[k] index:r.location+k stage:1];
}
- (void)setFragmentBuffers:(const id<MTLBuffer> __unsafe_unretained [])b offsets:(const NSUInteger [])o withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self buffer:b[k] offset:o[k] index:r.location+k stage:2];
}
- (void)setVertexBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {[self bytes:p length:n index:i stage:1];}
- (void)setFragmentBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {[self bytes:p length:n index:i stage:2];}
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {[self texture:t index:i stage:1];}
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {
 if(self.compositor) {
  if(t && [(id)t isKindOfClass:[NBTexture class]] && [(NBTexture *)t surface]) {
   IOSurfaceRef surface=[(NBTexture *)t surface];
   const size_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface);
   const MTLPixelFormat format=(MTLPixelFormat)[(NBTexture *)t descriptor].format;
   if(compositorLogging() && gCompositorMapsImported.load() && gCompositorTextureLogs++<16) {
    double mean[3]={-1,-1,-1};surfaceMean(surface,mean);
    NBLOG(@"native-metal: compositor texture %u %zux%zu row %zu format %lu mean %.1f %.1f %.1f",
          IOSurfaceGetID(surface),width,height,IOSurfaceGetBytesPerRow(surface),
          (unsigned long)format,mean[0],mean[1],mean[2]);
   }
  }
 }
 [self texture:t index:i stage:2];
}
- (void)setFragmentTextures:(const id<MTLTexture> __unsafe_unretained [])t withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self texture:t[k] index:r.location+k stage:2];
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {[self sampler:s index:i stage:1];}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {[self sampler:s index:i stage:2];}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state {
 if(state && ![(id)state isKindOfClass:[NBDepthStencil class]]){[self.commandBuffer refuse:@"foreign depth/stencil state"];return;}
 [self check:nmb_render_set_depth_stencil(self.handle,state?[(NBDepthStencil *)state handle]:nullptr) what:"setDepthStencilState"];
}
- (void)setViewport:(MTLViewport)v {
 const double values[6]={v.originX,v.originY,v.width,v.height,v.znear,v.zfar};
 if(self.resolves && gViewportProbes++<3)
  NBLOG(@"native-metal: resolve pass viewport %.1f,%.1f %.1fx%.1f z %.3f..%.3f",v.originX,v.originY,v.width,v.height,v.znear,v.zfar);
 if(self.compositor) gCompositorLastViewport=v;
 if(self.compositor && compositorLogging() && gCompositorMapsImported.load() && gCompositorViewportLogs++<16)
  NBLOG(@"native-metal: compositor viewport %.1f,%.1f %.1fx%.1f z %.3f..%.3f",v.originX,v.originY,v.width,v.height,v.znear,v.zfar);
 [self check:nmb_render_set_viewport(self.handle,values) what:"setViewport"];
}
- (void)setScissorRect:(MTLScissorRect)r {
 const uint64_t values[4]={r.x,r.y,r.width,r.height};
 if(self.resolves && gScissorProbes++<3)
  NBLOG(@"native-metal: resolve pass scissor %llu,%llu %llux%llu",(unsigned long long)r.x,(unsigned long long)r.y,(unsigned long long)r.width,(unsigned long long)r.height);
 if(self.compositor) {
  gCompositorLastScissor=r;
  if(r.x==0 && r.y==0 && r.width>=1125 && r.height>=1461)gCompositorPassFull=YES;
 }
 if(self.compositor && compositorLogging() && gCompositorMapsImported.load() && gCompositorScissorLogs++<16)
  NBLOG(@"native-metal: compositor scissor %llu,%llu %llux%llu",(unsigned long long)r.x,(unsigned long long)r.y,(unsigned long long)r.width,(unsigned long long)r.height);
 [self check:nmb_render_set_scissor(self.handle,values) what:"setScissorRect"];
}
// The runtime takes cull mode, winding and fill mode together; this encoder keeps Metal's defaults until each is set.
- (void)raster {
 NSNumber *cull=objc_getAssociatedObject(self,"cull"),*winding=objc_getAssociatedObject(self,"winding"),*fill=objc_getAssociatedObject(self,"fill");
 [self check:nmb_render_set_raster(self.handle,cull.unsignedLongLongValue,winding.unsignedLongLongValue,fill.unsignedLongLongValue) what:"raster state"];
}
- (void)setCullMode:(MTLCullMode)m {objc_setAssociatedObject(self,"cull",@(m),OBJC_ASSOCIATION_RETAIN);[self raster];}
- (void)setFrontFacingWinding:(MTLWinding)w {objc_setAssociatedObject(self,"winding",@(w),OBJC_ASSOCIATION_RETAIN);[self raster];}
- (void)setTriangleFillMode:(MTLTriangleFillMode)f {objc_setAssociatedObject(self,"fill",@(f),OBJC_ASSOCIATION_RETAIN);[self raster];}
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)clamp {
 [self check:nmb_render_set_depth_bias(self.handle,bias,slope,clamp) what:"setDepthBias"];
}
- (void)setLineWidth:(float)width {[self check:nmb_render_set_line_width(self.handle,width) what:"setLineWidth"];}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset {
 [self check:nmb_render_set_visibility_mode(self.handle,mode,offset) what:"setVisibilityResultMode"];
}
- (void)setFragmentTexture:(id<MTLTexture>)t atTextureIndex:(NSUInteger)ti samplerState:(id<MTLSamplerState>)s atSamplerIndex:(NSUInteger)si {
 [self texture:t index:ti stage:2];[self sampler:s index:si stage:2];
}
// Tile shaders and imageblock tile memory (Apple GPU families 4 and up) are not offered: supportsTileShaders answers no, and a call that
// reaches one anyway fails its command buffer.
- (NSUInteger)tileWidth {return 0;}
- (NSUInteger)tileHeight {return 0;}
// VectorKit asks for the clip mode on every render encoder; Metal's default (clip) is what the encoder already uses.
- (void)setDepthClipMode:(MTLDepthClipMode)mode {(void)mode;}
- (void)setTileTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {(void)t;(void)i;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)setTileBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {(void)p;(void)n;(void)i;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)dispatchThreadsPerTile:(MTLSize)size {(void)size;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)dispatchThreadsPerTile:(MTLSize)size inRegion:(MTLRegion)region {(void)size;(void)region;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)setStencilReferenceValue:(uint32_t)v {[self check:nmb_render_set_stencil_reference(self.handle,v,v) what:"setStencilReferenceValue"];}
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b {
 [self check:nmb_render_set_stencil_reference(self.handle,f,b) what:"setStencilReferenceValues"];
}
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a {
 const float c[4]={r,g,b,a};[self check:nmb_render_set_blend_color(self.handle,c) what:"setBlendColor"];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i baseInstance:(NSUInteger)b {
 gDraws++;self.commandBuffer->encodedWork.draws++;
 if(self.compositor && compositorOnlyMap() && !compositorMapTextureBound())return;
 if(self.compositor && compositorLogging() && gCompositorMapsImported.load() && gCompositorDrawLogs++<16)
  NBLOG(@"native-metal: compositor draw type %lu vertices %lu..%lu instances %lu",(unsigned long)t,(unsigned long)s,(unsigned long)n,(unsigned long)i);
 if(self.compositor)logCompositorMapsDraw("primitives",(unsigned long)n);
 if(self.compositor && compositorLogging() && gCompositorMapsImported.load() && sampleCompositorDraw()) {
  gCompositorTraceLogs++;
  logCompositorTrace("primitives",(unsigned long)n,0);
 }
 [self check:nmb_render_draw(self.handle,t,(uint32_t)s,(uint32_t)n,(uint32_t)i,(uint32_t)b) what:"drawPrimitives"];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i {
 [self drawPrimitives:t vertexStart:s vertexCount:n instanceCount:i baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n {
 [self drawPrimitives:t vertexStart:s vertexCount:n instanceCount:1 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o
                instanceCount:(NSUInteger)i baseVertex:(NSInteger)v baseInstance:(NSUInteger)bi {
 if(![(id)b isKindOfClass:[NBBuffer class]]){[self.commandBuffer refuse:@"foreign index buffer"];return;}
 [self.commandBuffer.resourceOwners addObject:b];
 gDraws++;self.commandBuffer->encodedWork.draws++;
 if(self.compositor && compositorOnlyMap() && !compositorMapTextureBound())return;
 if(self.compositor) {
  gCompositorIndexBuffer=(NBBuffer *)b;
  gCompositorIndexOffset=o;
  gCompositorIndexCount=n;
  gCompositorIndexType=k;
 }
 if(self.compositor && compositorLogging() && gCompositorMapsImported.load() && gCompositorDrawLogs++<16)
  NBLOG(@"native-metal: compositor draw indexed type %lu indices %lu instances %lu baseVertex %ld",(unsigned long)t,(unsigned long)n,(unsigned long)i,(long)v);
 if(self.compositor)logCompositorMapsDraw("indexed",(unsigned long)n);
 if(self.compositor && compositorLogging() && gCompositorMapsImported.load() && sampleCompositorDraw()) {
  gCompositorTraceLogs++;
  logCompositorTrace("indexed",(unsigned long)n,(long)v);
 }
 [self check:nmb_render_draw_indexed(self.handle,t,(uint32_t)n,k,[(NBBuffer *)b handle],o,(uint32_t)i,(int32_t)v,(uint32_t)bi) what:"drawIndexedPrimitives"];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o
                instanceCount:(NSUInteger)i {
 [self drawIndexedPrimitives:t indexCount:n indexType:k indexBuffer:b indexBufferOffset:o instanceCount:i baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o {
 [self drawIndexedPrimitives:t indexCount:n indexType:k indexBuffer:b indexBufferOffset:o instanceCount:1 baseVertex:0 baseInstance:0];
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s {(void)r;(void)u;(void)s;}
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages {[self fence:fence stages:stages update:true];}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages {[self fence:fence stages:stages update:false];}
@end

@interface NBBlitEncoder : NBEncoder
@end
@implementation NBBlitEncoder
// The arguments are passed as a plain array: an NSArray literal raises on a nil element, and a nil resource (a refused allocation) must fail the
// command buffer like any invalid argument, not abort the host process.
#define NB_OBJECTS(...) ((__unsafe_unretained id[]){__VA_ARGS__})
- (bool)buffers:(__unsafe_unretained id *)objects count:(size_t)count {
 for(size_t i=0;i<count;i++)if(![objects[i] isKindOfClass:[NBBuffer class]]){[self.commandBuffer refuse:@"missing or foreign blit buffer"];return false;}
 for(size_t i=0;i<count;i++)[self.commandBuffer.resourceOwners addObject:objects[i]];
 return true;
}
- (bool)textures:(__unsafe_unretained id *)objects count:(size_t)count {
 for(size_t i=0;i<count;i++) {
  id o=objects[i];
  if(![o isKindOfClass:[NBTexture class]]){[self.commandBuffer refuse:@"missing or foreign blit texture"];return false;}
  [self.commandBuffer.resourceOwners addObject:o];
  if([(NBTexture *)o surface])[self.commandBuffer.surfaces addObject:o];
 }
 return true;
}
- (void)copyFromBuffer:(id<MTLBuffer>)s sourceOffset:(NSUInteger)so toBuffer:(id<MTLBuffer>)d destinationOffset:(NSUInteger)dO size:(NSUInteger)n {
 if(![self buffers:NB_OBJECTS(s,d) count:2])return;
 [self check:nmb_blit_copy_buffer(self.handle,[(NBBuffer *)s handle],so,[(NBBuffer *)d handle],dO,n) what:"copyFromBuffer:toBuffer:"];
}
- (void)fillBuffer:(id<MTLBuffer>)b range:(NSRange)r value:(uint8_t)v {
 if(![self buffers:NB_OBJECTS(b) count:1])return;
 [self check:nmb_blit_fill_buffer(self.handle,[(NBBuffer *)b handle],r.location,r.location+r.length,v) what:"fillBuffer"];
}
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)z
              toTexture:(id<MTLTexture>)d destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dO {
 if(![self textures:NB_OBJECTS(s,d) count:2])return;
 const uint64_t a[3]={so.x,so.y,so.z},size[3]={z.width,z.height,z.depth},b[3]={dO.x,dO.y,dO.z};
 [self check:nmb_blit_copy_texture(self.handle,[(NBTexture *)s handle],ss,sl,a,size,[(NBTexture *)d handle],ds,dl,b) what:"copyFromTexture:toTexture:"];
}
- (void)copyFromTexture:(id<MTLTexture>)s toTexture:(id<MTLTexture>)d {
 if(![self textures:NB_OBJECTS(s,d) count:2])return;
 const NSUInteger levels=MIN(s.mipmapLevelCount,d.mipmapLevelCount),slices=MIN(s.arrayLength,d.arrayLength);
 for(NSUInteger slice=0;slice<slices;slice++)for(NSUInteger level=0;level<levels;level++) {
  MTLSize size=MTLSizeMake(MAX(s.width>>level,(NSUInteger)1),MAX(s.height>>level,(NSUInteger)1),MAX(s.depth>>level,(NSUInteger)1));
  [self copyFromTexture:s sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0,0,0) sourceSize:size toTexture:d destinationSlice:slice
       destinationLevel:level destinationOrigin:MTLOriginMake(0,0,0)];
 }
}
- (void)copyFromBuffer:(id<MTLBuffer>)s sourceOffset:(NSUInteger)o sourceBytesPerRow:(NSUInteger)row sourceBytesPerImage:(NSUInteger)image
            sourceSize:(MTLSize)z toTexture:(id<MTLTexture>)d destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)dO {
 if(![self buffers:NB_OBJECTS(s) count:1] || ![self textures:NB_OBJECTS(d) count:1])return;
 const uint64_t size[3]={z.width,z.height,z.depth},b[3]={dO.x,dO.y,dO.z};
 [self check:nmb_blit_buffer_to_texture(self.handle,[(NBBuffer *)s handle],o,row,image,size,[(NBTexture *)d handle],slice,level,b) what:"copyFromBuffer:toTexture:"];
}
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)z
               toBuffer:(id<MTLBuffer>)d destinationOffset:(NSUInteger)o destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)image {
 if(![self textures:NB_OBJECTS(s) count:1] || ![self buffers:NB_OBJECTS(d) count:1])return;
 const uint64_t a[3]={so.x,so.y,so.z},size[3]={z.width,z.height,z.depth};
 [self check:nmb_blit_texture_to_buffer(self.handle,[(NBTexture *)s handle],slice,level,a,size,[(NBBuffer *)d handle],o,row,image) what:"copyFromTexture:toBuffer:"];
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)t {
 if(![self textures:NB_OBJECTS(t) count:1])return;
 [self check:nmb_blit_generate_mipmaps(self.handle,[(NBTexture *)t handle]) what:"generateMipmapsForTexture"];
}
- (void)synchronizeResource:(id<MTLResource>)r {(void)r;}
@end

static void completed(void *context);
static void scheduled(void *context);
@implementation NBCommandBuffer
- (instancetype)init {
 if((self=[super init])){_scheduledHandlers=[NSMutableArray array];_completedHandlers=[NSMutableArray array];_presentations=[NSMutableArray array];_surfaces=[NSMutableSet set];_drawables=[NSMutableSet set];_resourceOwners=[NSMutableSet set];_handlers=dispatch_group_create();_schedulingHandlers=dispatch_group_create();}
 if(self)createdUs=nowUs();
 return self;
}
- (void)dealloc {nmb_command_buffer_release(_handle);}
- (id<MTLCommandQueue>)commandQueue {return (id<MTLCommandQueue>)_queue;}
- (BOOL)retainedReferences {return YES;}
// Protected content is not supported (the runtime's AppleOnlyCall::SetProtectionOptions takes Metal's default only): any other option fails
// the command buffer.
- (uint64_t)protectionOptions {return 0;}
- (void)setProtectionOptions:(uint64_t)options {if(options)[self refuse:[NSString stringWithFormat:@"protection options 0x%llx",options]];}
- (void)refuse:(NSString *)what {
 if(!self.encodeFailure){self.encodeFailure=what;NBLOG(@"native-metal: command buffer refused: %@",what);}
}
- (MTLCommandBufferStatus)status {
 if(self.failedLocally)return MTLCommandBufferStatusError;
 return (MTLCommandBufferStatus)nmb_command_buffer_status(_handle);
}
- (NSError *)error {
 if(self.failedLocally)return nbError(self.encodeFailure);
 if(self.status!=MTLCommandBufferStatusError)return nil;
 char text[512]={};nmb_command_buffer_error(_handle,text,sizeof text);
 return nbError([NSString stringWithUTF8String:text]);
}
// Debug groups and cache hints name work for tools and the driver's caches; they change nothing the GPU computes here.
- (void)pushDebugGroup:(NSString *)name {(void)name;}
- (void)popDebugGroup {}
- (void)encodeCacheHintTag:(uint64_t)tag resourceGroups:(const id __unsafe_unretained [])groups count:(NSUInteger)count {(void)tag;(void)groups;(void)count;}
- (void)encodeCacheHintFinalize:(uint64_t)tag resourceGroups:(const id __unsafe_unretained [])groups count:(NSUInteger)count {(void)tag;(void)groups;(void)count;}
// The kernel driver's own submission times are not recorded: 0 is Metal's answer where they are unavailable.
- (CFTimeInterval)kernelStartTime {return 0;}
- (CFTimeInterval)kernelEndTime {return 0;}
- (BOOL)commitAndWaitUntilSubmitted {[(id<MTLCommandBuffer>)self commit];[self waitUntilScheduled];return !self.failedLocally;}
- (CFTimeInterval)GPUStartTime {return nmb_command_buffer_gpu_time(_handle,false);}
- (CFTimeInterval)GPUEndTime {return nmb_command_buffer_gpu_time(_handle,true);}
- (id)encoder:(NBEncoder *)encoder handle:(NmbEncoder *)handle what:(NSString *)what {
 if(self.committed){[self refuse:[what stringByAppendingString:@" after commit"]];return nil;}
 if(!handle){[self refuse:[NSString stringWithFormat:@"%@: %@",what,lastError()]];return nil;}
 encoder.handle=handle;encoder.commandBuffer=self;return encoder;
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
 return [self encoder:[NBComputeEncoder new] handle:self.committed?nullptr:nmb_compute_encoder_new(_handle) what:@"computeCommandEncoder"];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)type {
 if(type!=MTLDispatchTypeSerial){[self refuse:@"concurrent compute dispatch"];return nil;}
 return [self computeCommandEncoder];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
 gBlits++;encodedWork.blits++;
 return [self encoder:[NBBlitEncoder new] handle:self.committed?nullptr:nmb_blit_encoder_new(_handle) what:@"blitCommandEncoder"];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d {
 NmbRenderPassDescriptor pass={};
 {
  id<MTLTexture> first=d.colorAttachments[0].texture;
  if(first) {
   const uint64_t pixels=(uint64_t)first.width*first.height;
   gPasses++;gPassPixels+=pixels;encodedWork.passes++;encodedWork.pixels+=pixels;
   uint64_t seen=gBiggestPass.load();while(pixels>seen && !gBiggestPass.compare_exchange_weak(seen,pixels)){}
   if(pixels>=2000000)gFullScreenPasses++;
  }
 }
 bool resolvingPass=false;
 bool compositorPass=false;
 auto attachment=[&](MTLRenderPassAttachmentDescriptor *a,NmbPassAttachment &out)->bool {
  if(!a.texture)return true;
  if(![(id)a.texture isKindOfClass:[NBTexture class]])return false;
  NBTexture *texture=(NBTexture *)a.texture;if(texture.surface)[_surfaces addObject:texture];
  if(texture.surface && isDisplaySurface(texture.surface))compositorPass=true;
  [_resourceOwners addObject:texture];
  out.texture=texture.handle;out.level=a.level;out.slice=a.slice;out.depth_plane=a.depthPlane;out.load=a.loadAction;out.store=a.storeAction;
  /* The resolving store action writes this texture at the end of the pass; without it the MSAA
     render (VectorKit draws 4x) never reaches the drawable and the canvas stays black. */
  if(a.resolveTexture) {
   if(![(id)a.resolveTexture isKindOfClass:[NBTexture class]])return false;
   NBTexture *resolve=(NBTexture *)a.resolveTexture;if(resolve.surface)[_surfaces addObject:resolve];
   if(resolve.surface && isDisplaySurface(resolve.surface))compositorPass=true;
   [_resourceOwners addObject:resolve];
   out.resolve=resolve.handle;out.resolve_level=a.resolveLevel;out.resolve_slice=a.resolveSlice;out.resolve_depth_plane=a.resolveDepthPlane;
   // The command buffer owns the surface through `_surfaces` until `finish` probes it.
   if(resolve.surface){_probeSurface=resolve.surface;registerSurfaceCommand(resolve.surface,self);gLastResolveSurface.store(IOSurfaceGetID(resolve.surface));}
   resolvingPass=true;
   if(gResolves++==0)NBLOG(@"native-metal: pass resolves into %lux%lu (surface %d, samples %lu)",
       (unsigned long)resolve.width,(unsigned long)resolve.height,resolve.surface!=nil,(unsigned long)texture.sampleCount);
  }
  return true;
 };
 for(unsigned i=0;i<8;i++) {
  MTLRenderPassColorAttachmentDescriptor *c=d.colorAttachments[i];
  if(!attachment(c,pass.colors[i])){[self refuse:@"foreign color attachment"];return nil;}
  pass.colors[i].clear[0]=c.clearColor.red;pass.colors[i].clear[1]=c.clearColor.green;pass.colors[i].clear[2]=c.clearColor.blue;pass.colors[i].clear[3]=c.clearColor.alpha;
 }
 if(compositorPass && compositorOnlyMap()) {
  pass.colors[0].load=MTLLoadActionClear;
  pass.colors[0].clear[0]=0;pass.colors[0].clear[1]=0;pass.colors[0].clear[2]=0;pass.colors[0].clear[3]=1;
 }
 if(!attachment(d.depthAttachment,pass.depth) || !attachment(d.stencilAttachment,pass.stencil)){[self refuse:@"foreign depth/stencil attachment"];return nil;}
 pass.depth.clear[0]=d.depthAttachment.clearDepth;pass.stencil.clear[0]=d.stencilAttachment.clearStencil;
 pass.width=d.renderTargetWidth;pass.height=d.renderTargetHeight;pass.array_length=d.renderTargetArrayLength;pass.samples=d.defaultRasterSampleCount;
 if(resolvingPass && gPassProbes++<4) {
  NBLOG(@"native-metal: resolve pass %lux%lu raster samples %lu",(unsigned long)pass.width,(unsigned long)pass.height,(unsigned long)pass.samples);
  // The store actions decide whether a memoryless multisample attachment can stand in for the
  // app's private one: `MultisampleResolve` and `DontCare` need no contents, `Store` and
  // `StoreAndMultisampleResolve` do.
  for(unsigned i=0;i<8;i++) {
   MTLRenderPassColorAttachmentDescriptor *c=d.colorAttachments[i];
   if(!c.texture || ![c.texture isKindOfClass:[NBTexture class]])continue;
   NBTexture *t=(NBTexture *)c.texture,*r=[c.resolveTexture isKindOfClass:[NBTexture class]]?(NBTexture *)c.resolveTexture:nil;
   NmbTextureDescriptor td={},rd={};nmb_texture_describe(t.handle,&td);if(r)nmb_texture_describe(r.handle,&rd);
   NBLOG(@"native-metal: resolve pass color %u load %lu store %lu usage %llu samples %lu storage %u; resolve usage %llu storage %u",
         i,(unsigned long)c.loadAction,(unsigned long)c.storeAction,(unsigned long long)t.descriptor.usage,
         (unsigned long)td.samples,(unsigned)((td.options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift),
         r?(unsigned long long)r.descriptor.usage:0ULL,
         r?(unsigned)((rd.options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift):0U);
  }
  if(d.depthAttachment.texture && [d.depthAttachment.texture isKindOfClass:[NBTexture class]]) {
   NBTexture *t=(NBTexture *)d.depthAttachment.texture;NmbTextureDescriptor td={};nmb_texture_describe(t.handle,&td);
   NBLOG(@"native-metal: resolve pass depth load %lu store %lu usage %llu samples %lu storage %u",
         (unsigned long)d.depthAttachment.loadAction,(unsigned long)d.depthAttachment.storeAction,
         (unsigned long long)t.descriptor.usage,(unsigned long)td.samples,
         (unsigned)((td.options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift));
  }
 }
 if(d.visibilityResultBuffer) {
  if(![(id)d.visibilityResultBuffer isKindOfClass:[NBBuffer class]]){[self refuse:@"foreign visibility result buffer"];return nil;}
  [_resourceOwners addObject:d.visibilityResultBuffer];
  pass.visibility=[(NBBuffer *)d.visibilityResultBuffer handle];
 }
 NBRenderEncoder *encoder=[NBRenderEncoder new];encoder.resolves=resolvingPass;encoder.compositor=compositorPass;
 if(compositorPass) {
  self.compositorWork=YES;
  gCompositorVertexBuffer=nil;gCompositorVertexOffset=0;gCompositorVertexBufferIndex=0;
  gCompositorVertexBytesLength=0;gCompositorFragmentBytesLength=0;
  for(unsigned i=0;i<8;i++) {
   gCompositorDrawTextures[i]=nil;gCompositorVertexBuffers[i]=nil;gCompositorVertexOffsets[i]=0;
   gCompositorFragmentBuffers[i]=nil;gCompositorFragmentOffsets[i]=0;gCompositorFragmentBufferSet[i]=NO;
   gCompositorFragmentBytesLengths[i]=0;gCompositorFragmentBytesSet[i]=NO;
  }
  for(unsigned i=0;i<16;i++)gCompositorFragmentSamplers[i]=nil;
  gCompositorIndexBuffer=nil;gCompositorIndexOffset=0;gCompositorIndexCount=0;gCompositorIndexType=MTLIndexTypeUInt16;
  gCompositorDrawPipeline=nullptr;
  gCompositorDrawVertexName=nil;gCompositorDrawFragmentName=nil;
  gCompositorDrawVertexConstants=nil;gCompositorDrawFragmentConstants=nil;
  gCompositorDrawVertexDescriptor=nil;gCompositorDrawColorAttachments=nil;
  id passTarget=d.colorAttachments[0].texture;
  gCompositorPassTarget=([passTarget isKindOfClass:[NBTexture class]] && [(NBTexture *)passTarget surface])?
    IOSurfaceGetID([(NBTexture *)passTarget surface]):0;
  gCompositorPassTexture=([passTarget isKindOfClass:[NBTexture class]] && [(NBTexture *)passTarget surface])?
    (NBTexture *)passTarget:nil;
  id passTarget1=d.colorAttachments[1].texture;
  gCompositorPassTarget1=([passTarget1 isKindOfClass:[NBTexture class]] && [(NBTexture *)passTarget1 surface])?
    IOSurfaceGetID([(NBTexture *)passTarget1 surface]):0;
  gCompositorPassTexture1=([passTarget1 isKindOfClass:[NBTexture class]] && [(NBTexture *)passTarget1 surface])?
    (NBTexture *)passTarget1:nil;
  gCompositorPassMapDraw=NO;
  gCompositorPassFull=NO;
  gCompositorPassClear[0]=d.colorAttachments[0].clearColor.red;
  gCompositorPassClear[1]=d.colorAttachments[0].clearColor.green;
  gCompositorPassClear[2]=d.colorAttachments[0].clearColor.blue;
  gCompositorPassClear[3]=d.colorAttachments[0].clearColor.alpha;
  gCompositorPassLoad=(NSUInteger)d.colorAttachments[0].loadAction;
  gCompositorPassStore=(NSUInteger)d.colorAttachments[0].storeAction;
 }
 if(compositorPass && compositorLogging() && gCompositorMapsImported.load() && gCompositorPassLogs++<8) {
  id target=d.colorAttachments[0].texture;
  const uint32_t targetID=([target isKindOfClass:[NBTexture class]] && [(NBTexture *)target surface])?IOSurfaceGetID([(NBTexture *)target surface]):0;
  NBLOG(@"native-metal: compositor pass %lux%lu samples %lu target %u clear %.3f %.3f %.3f %.3f load %lu store %lu",
        (unsigned long)pass.width,(unsigned long)pass.height,(unsigned long)pass.samples,targetID,
        d.colorAttachments[0].clearColor.red,d.colorAttachments[0].clearColor.green,
        d.colorAttachments[0].clearColor.blue,d.colorAttachments[0].clearColor.alpha,
        (unsigned long)d.colorAttachments[0].loadAction,(unsigned long)d.colorAttachments[0].storeAction);
 }
 return [self encoder:encoder handle:self.committed?nullptr:nmb_render_encoder_new(_handle,&pass) what:@"renderCommandEncoder"];
}
- (void)addScheduledHandler:(MTLCommandBufferHandler)block {
 if(!block)return;
 BOOL late=NO;
 @synchronized(self){if(_schedulingDelivered)late=YES;else [_scheduledHandlers addObject:[block copy]];}
 // A handler added after the command buffer scheduled still runs, as Metal's does.
 if(late){
  if(gLateScheduled++<4)NBLOG(@"native-metal: scheduled handler added after scheduling");
  block((id<MTLCommandBuffer>)self);
 }
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
 if(!block)return;
 BOOL late=NO;
 @synchronized(self){if(self.finished)late=YES;else [_completedHandlers addObject:[block copy]];}
 // A handler added after the command buffer completed still runs, as Metal's does: the app's
 // first-frame callbacks can arrive after a fast command buffer has already finished.
 if(late){
  if(gLateCompleted++<4)NBLOG(@"native-metal: completed handler added after completion");
  dispatch_queue_t queue=_queue.completionQueue;
  if(queue)dispatch_async(queue,^{block((id<MTLCommandBuffer>)self);});else block((id<MTLCommandBuffer>)self);
 }
}
// QuartzCore's drawable is real and owns the IOSurface this command buffer resolves into. Presenting it is the only
// way the window server learns the frame is ready: without it the layer's three drawables run out and the render
// loop stops after its first frames. The runtime's completion orders the present after the GPU writes, so the
// compositor never samples a half-resolved surface.
- (void)queuePresentation:(void (^)(void))block {
 BOOL late=NO;
 @synchronized(self){
  if(self.finished)late=YES;else [_presentations addObject:[block copy]];
 }
 // A caller that presents after completion (unusual but legal on the drawable) still gets its frame shown.
 if(late)block();
}
// The drawable's texture is the IOSurface the layer shows. Keep it (and its surface) through
// completion so `finish` can probe the exact bytes the compositor will sample.
- (void)addDrawable:(id)drawable {
 id texture=[(id)drawable texture];
 if(![texture isKindOfClass:[NBTexture class]])return;
 NBTexture *t=(NBTexture *)texture;
 if(!t.surface)return;
 @synchronized(self){[_drawables addObject:t];[_surfaces addObject:t];}
}
- (void)presentDrawable:(id<MTLDrawable>)drawable {
 if(!drawable)return;
 if(gPresentCalls++<8)NBLOG(@"native-metal: present drawable %@",NSStringFromClass([drawable class]));
 [self addDrawable:drawable];
 [self queuePresentation:^{[drawable present];}];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)presentationTime {
 if(!drawable)return;
 if(gPresentCalls++<8)NBLOG(@"native-metal: present drawable %@ at %.3f",NSStringFromClass([drawable class]),presentationTime);
 [self addDrawable:drawable];
 [self queuePresentation:^{[drawable presentAtTime:presentationTime];}];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration {
 if(!drawable)return;
 if(gPresentCalls++<8)NBLOG(@"native-metal: present drawable %@ after %.3f",NSStringFromClass([drawable class]),duration);
 [self addDrawable:drawable];
 [self queuePresentation:^{[drawable presentAfterMinimumDuration:duration];}];
}
- (void)enqueue {}
- (void)event:(id<MTLEvent>)event value:(uint64_t)value signal:(bool)signal {
 if(![(id)event isKindOfClass:[NBEvent class]]){[self refuse:@"foreign event"];return;}
 if(self.committed){[self refuse:@"event encoded after commit"];return;}
 NmbEvent *handle=[(NBEvent *)event handle];
 if(!(signal?nmb_command_buffer_signal_event(_handle,handle,value):nmb_command_buffer_wait_event(_handle,handle,value)))
  [self refuse:[NSString stringWithFormat:@"%s: %@",signal?"encodeSignalEvent":"encodeWaitForEvent",lastError()]];
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value {[self event:event value:value signal:true];}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value {[self event:event value:value signal:false];}
// The runtime has submitted the work. Deliver scheduling without waiting for GPU completion.
- (void)didSchedule {
 {
  const uint64_t took=nowUs()-self.committedUs;
  std::lock_guard<std::mutex> lock(gCommitLock);
  CommitRecord &r=gCommitRing[self.commitIndex%32];
  if(r.index==self.commitIndex)r.scheduledUs=took;
 }
 NSArray *handlers;
 @synchronized(self){
  _schedulingDelivered=YES;handlers=[_scheduledHandlers copy];[_scheduledHandlers removeAllObjects];
 }
 void (^run)(void)=^{
  for(MTLCommandBufferHandler block in handlers)block((id<MTLCommandBuffer>)self);
  dispatch_group_leave(self->_schedulingHandlers);
 };
 // Run on the runtime's scheduled-handler thread, preserving its ordering and own-wait
 // deadlock checks. The queue's completionQueue routes completed handlers only.
 run();
}
// After completion (or a refusal): invalidate the CPU's view of imported surfaces, then completed handlers, once.
- (void)finish {
 flushSurfaces(_surfaces);
 if(self.compositorWork)dumpCompositorDisplays(self.commitIndex);
 // The first few resolved frames, then at most one every five seconds: does the drawable hold
 // the render at all, and does it change once the map has had time to draw? Time-based, because
 // Maps commits slowly and a frame-count cadence may never reach a later frame.
 const uint64_t probes=gSurfaceProbes.fetch_add(1);
 static std::atomic<uint64_t> lastProbeUs;
 bool probeNow=probes<4;
 if(!probeNow) {
  const uint64_t now=nowUs();
  uint64_t last=lastProbeUs.load();
  probeNow=now-last>5000000 && lastProbeUs.compare_exchange_strong(last,now);
 }
 if(_probeSurface) {
  if(probeNow)probeResolvedSurface(_probeSurface,self.commitIndex,!self.failedLocally);
  unregisterSurfaceCommand(_probeSurface,self);
 }
 // The surface the app actually presents, which may not be the last resolve (offscreen tiles
 // resolve too). A grey drawable here means the frame never reached the layer's IOSurface.
 NSArray *drawables;
 @synchronized(self){drawables=[_drawables copy];[_drawables removeAllObjects];}
 if(drawables.count && probeNow)
  for(NBTexture *texture in drawables)probeDrawableSurface(texture.surface,self.commitIndex,!self.failedLocally);
 // Present after the probe has read the completed surface. A local refusal never reached the GPU, so its
 // drawable still holds the caller's previous frame and must not be presented.
 NSArray *presentations;
 @synchronized(self){self.finished=YES;presentations=[_presentations copy];[_presentations removeAllObjects];}
 if(_probeSurface && presentations.count==0 && gMissingPresentations++<8)
  NBLOG(@"native-metal: resolving command buffer %u has no presentation",self.commitIndex);
 static std::atomic<uint64_t> presentationThreadLogs;
 if(presentations.count && presentationThreadLogs++<4)
  NBLOG(@"native-metal: presenting %lu frame(s) on the %s thread",(unsigned long)presentations.count,
        [NSThread isMainThread]?"main":"completion");
 if(!self.failedLocally)for(void (^present)(void) in presentations)present();
 // Actual GPU completion (or a local refusal that never submitted) is the
 // release point. A retained completed command must not pin every old frame.
 [_surfaces removeAllObjects];[_resourceOwners removeAllObjects];
 @synchronized(gInFlight){[gInFlight removeObject:self];}
 NSArray *completedHandlers;
 @synchronized(self){
  // A frontend refusal or a failed submission never scheduled. Unblock its waiter without inventing a scheduled event.
  if(!_schedulingDelivered){_schedulingDelivered=YES;[_scheduledHandlers removeAllObjects];dispatch_group_leave(_schedulingHandlers);}
  completedHandlers=[_completedHandlers copy];[_completedHandlers removeAllObjects];
 }
 void (^run)(void)=^{
  for(MTLCommandBufferHandler block in completedHandlers)block((id<MTLCommandBuffer>)self);
  dispatch_group_leave(self->_handlers);
 };
 dispatch_queue_t queue=_queue.completionQueue;
 if(queue)dispatch_async(queue,run);else run();
}
- (void)commit {
 if(self.committed){NBLOG(@"native-metal: commit twice");return;}
 self.committed=YES;
 self.committedUs=nowUs();
 {
  std::lock_guard<std::mutex> lock(gCommitLock);
  // Assign once under the same lock as publication. A concurrent commit cannot reuse this index.
  const uint32_t index=(uint32_t)(gCommits.fetch_add(1)+1);self.commitIndex=index;
  CommitRecord &r=gCommitRing[index%32];
  r={};r.index=index;r.committedUs=self.committedUs;r.ageUs=self.committedUs-createdUs;r.work=encodedWork;
  r.mapRestores=gCompositorMapRestores.load();
 }
 dispatch_group_enter(_handlers);
 dispatch_group_enter(_schedulingHandlers);
 @synchronized(gInFlight){[gInFlight addObject:self];}
 if(!self.encodeFailure) {
  flushSurfaces(_surfaces);
  // Completion owns this reference; the runtime orders the non-owning scheduled callback before it.
  void *context=(__bridge_retained void *)self;
  if(nmb_command_buffer_on_completed(_handle,completed,context) &&
     nmb_command_buffer_on_scheduled(_handle,scheduled,context) && nmb_command_buffer_commit(_handle))return;
  (void)CFBridgingRelease(context);   // refused registration/commit cannot call the registered handlers
  [self refuse:[@"commit: " stringByAppendingString:lastError()]];
 }
 self.failedLocally=YES;gCommitFailures++;
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{[self finish];});
}
- (void)waitUntilCompleted {
 if(!self.committed)return;
 const uint64_t began=nowUs();
 if(!self.failedLocally)nmb_command_buffer_wait(_handle,0);
 dispatch_group_wait(_handlers,DISPATCH_TIME_FOREVER);
 gTimeWaitCompleted.add(began);
}
- (void)waitUntilScheduled {
 if(!self.committed)return;
 const uint64_t began=nowUs();
 if(!self.failedLocally && !nmb_command_buffer_wait_scheduled(_handle)){
  NBLOG(@"native-metal: waitUntilScheduled refused: %@",lastError());return;
 }
 dispatch_group_wait(_schedulingHandlers,DISPATCH_TIME_FOREVER);
 gTimeWaitScheduled.add(began);
}
@end
static void scheduled(void *context) {[(__bridge NBCommandBuffer *)context didSchedule];}
// The runtime's completion: the command buffer's own reference, taken at commit, is given back here.
static void completed(void *context) {
 gCompleted++;
 NBCommandBuffer *commandBuffer=(__bridge_transfer NBCommandBuffer *)context;
 {
  const uint64_t took=nowUs()-commandBuffer.committedUs;
  gTimeEncodeToCommit.count++;gTimeEncodeToCommit.total+=took;
  uint64_t seen=gTimeEncodeToCommit.slowest.load();while(took>seen && !gTimeEncodeToCommit.slowest.compare_exchange_weak(seen,took)){}
  std::lock_guard<std::mutex> lock(gCommitLock);
  CommitRecord &r=gCommitRing[commandBuffer.commitIndex%32];
  if(r.index==commandBuffer.commitIndex)r.callbackUs=took;
 }
 [commandBuffer finish];
}

@implementation NBQueue
- (void)dealloc {nmb_queue_release(_handle);}
- (id<MTLCommandBuffer>)commandBuffer {
 NmbCommandBuffer *handle=nmb_command_buffer_new(_handle);
 if(!handle){NBLOG(@"native-metal: commandBuffer refused: %@",lastError());return nil;}
 NBCommandBuffer *commandBuffer=[NBCommandBuffer new];commandBuffer.handle=handle;commandBuffer.queue=self;return (id<MTLCommandBuffer>)commandBuffer;
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {return [self commandBuffer];}
- (void)setSubmissionQueue:(dispatch_queue_t)queue {(void)queue;}   // submission happens on the caller's thread here
// setCompletionQueue: is the property's setter.
// GPU priorities are not applied (one hardware queue): reported as not applied.
- (BOOL)setGPUPriority:(NSUInteger)priority {(void)priority;return NO;}
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority {(void)priority;return NO;}
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)d {(void)d;return [self commandBuffer];}
@end

// ---- the device ----
template <typename T> static T failWith(NSError **error,NSString *what,T value) {
 noteProblem([NSString stringWithFormat:@"%@: %@",what,lastError()]);
 if(error)*error=nbError([NSString stringWithFormat:@"%@: %@",what,lastError()]);
 return value;
}
// Which of QuartzCore's paths asked for a pipeline (int-153: every one was made synchronously on its render thread and no generic pipeline
// was ever asked for): its return addresses as offsets from its image header (header 0x189429000 in the 21H461 cache, so offset +
// 0x189429000 is the address in that image's disassembly), the global feature flags it ORs into every context's flags, and its
// CA_DISABLE_GENERIC_SHADERS, CA_FORCE_GENERIC_SHADERS and CA_DISABLE_PRECOMPILED_PIPELINES debug options (ca_debug_options +0x55..0x57,
// read only where dladdr places that address in QuartzCore).
static std::string quartzCoreCallers() {
 /* SweetMetal2 (iOS 16.7): only the return addresses into QuartzCore, as offsets from its header. UniXNU's version also read
  * MetalContext fields and debug bytes at iPadOS 17.7.11 (21H461) offsets, which mean nothing here. */
 void *frames[24];const int n=backtrace(frames,24);
 std::string out="qc";char item[32];unsigned kept=0;
 for(int i=0;i<n && kept<8;i++) {
  Dl_info info{};
  if(!dladdr(frames[i],&info) || !info.dli_fname || !strstr(info.dli_fname,"/QuartzCore"))continue;
  snprintf(item,sizeof item," %lx",(unsigned long)((uintptr_t)frames[i]-(uintptr_t)info.dli_fbase));out+=item;++kept;
 }
 return out;
}
// What a creation cost beyond its wall time (int-156: a translation the host does in 6 ms took 665 ms on the tablet, whose single core is
// as fast): this thread's CPU time (user and system, microseconds) and the task's page faults, page-ins and context switches. A creation
// whose CPU time is near its wall time computed; one whose faults are many paid the 4 KiB fault path; one far below it waited.
struct NBCost {
 uint64_t user=0,system=0;int64_t faults=0,pageins=0,switches=0;
 static NBCost now() {
  NBCost c;thread_basic_info_data_t t{};mach_msg_type_number_t n=THREAD_BASIC_INFO_COUNT;mach_port_t self=mach_thread_self();
  if(thread_info(self,THREAD_BASIC_INFO,(thread_info_t)&t,&n)==KERN_SUCCESS) {
   c.user=(uint64_t)t.user_time.seconds*1000000+t.user_time.microseconds;c.system=(uint64_t)t.system_time.seconds*1000000+t.system_time.microseconds;
  }
  mach_port_deallocate(mach_task_self(),self);
  task_events_info_data_t e{};n=TASK_EVENTS_INFO_COUNT;
  if(task_info(mach_task_self(),TASK_EVENTS_INFO,(task_info_t)&e,&n)==KERN_SUCCESS){c.faults=e.faults;c.pageins=e.pageins;c.switches=e.csw;}
  return c;
 }
 std::string since(const NBCost &b) const {
  char text[128];snprintf(text,sizeof text," cpu=%llu sys=%llu flt=%lld pin=%lld csw=%lld",(unsigned long long)(user+system-b.user-b.system),
      (unsigned long long)(system-b.system),(long long)(faults-b.faults),(long long)(pageins-b.pageins),(long long)(switches-b.switches));
  return text;
 }
};
// One journal line of a render pipeline creation begun at `began` (microseconds), `refused` its refusal or null. The label is the
// caller's name for the pipeline (QuartzCore's: its spec's encoded name).
static void journalRenderPipeline(MTLRenderPipelineDescriptor *d,uint64_t began,const char *refused,const std::string &cost,NmbRenderPipeline *handle) {
 if(gJournalPath.empty())return;
 const uint64_t ended=nowUs();uint64_t tid=0;pthread_threadid_np(nullptr,&tid);
 char head[256];
 snprintf(head,sizeof head,"R t=%llu tid=%llu main=%d us=%llu ok=%d samples=%lu topo=%lu ds=%lu/%lu",(unsigned long long)((began-gJournalBegan)/1000),
     (unsigned long long)tid,pthread_main_np(),(unsigned long long)(ended-began),refused?0:1,(unsigned long)d.rasterSampleCount,
     (unsigned long)d.inputPrimitiveTopology,(unsigned long)d.depthAttachmentPixelFormat,(unsigned long)d.stencilAttachmentPixelFormat);
 std::string line=head;
 line+=cost;
 line+=" label=";line+=d.label.length?d.label.UTF8String:"-";
 snprintf(head,sizeof head," pipe=%p",(void *)handle);
 line+=head;
 for(unsigned i=0;i<8;i++) {
  MTLRenderPipelineColorAttachmentDescriptor *a=d.colorAttachments[i];if(a.pixelFormat==MTLPixelFormatInvalid)continue;
  snprintf(head,sizeof head," c%u=%lu:%lu:%d:%lu:%lu:%lu:%lu:%lu:%lu",i,(unsigned long)a.pixelFormat,(unsigned long)a.writeMask,(int)a.blendingEnabled,
      (unsigned long)a.sourceRGBBlendFactor,(unsigned long)a.destinationRGBBlendFactor,(unsigned long)a.rgbBlendOperation,(unsigned long)a.sourceAlphaBlendFactor,
      (unsigned long)a.destinationAlphaBlendFactor,(unsigned long)a.alphaBlendOperation);
  line+=head;
 }
 if(MTLVertexDescriptor *v=d.vertexDescriptor)for(unsigned i=0;i<31;i++) {
  MTLVertexAttributeDescriptor *a=v.attributes[i];if(a.format==MTLVertexFormatInvalid)continue;
  MTLVertexBufferLayoutDescriptor *l=v.layouts[a.bufferIndex<31?a.bufferIndex:0];
  snprintf(head,sizeof head," a%u=%lu:%lu:%lu:%lu:%lu:%lu",i,(unsigned long)a.format,(unsigned long)a.offset,(unsigned long)a.bufferIndex,(unsigned long)l.stride,
      (unsigned long)l.stepFunction,(unsigned long)l.stepRate);
  line+=head;
 }
 NBFunction *vf=[(id)d.vertexFunction isKindOfClass:[NBFunction class]]?(NBFunction *)d.vertexFunction:nil;
 NBFunction *ff=[(id)d.fragmentFunction isKindOfClass:[NBFunction class]]?(NBFunction *)d.fragmentFunction:nil;
 line+=" | v ";line+=vf?vf.name.UTF8String:"-";line+=" ";line+=vf?vf.constantsText:"";
 line+=" | f ";line+=ff?ff.name.UTF8String:"-";line+=" ";line+=ff?ff.constantsText:"";
 if(refused){line+=" | refused ";line+=refused;}
 line+=" | ";line+=quartzCoreCallers();
 for(char &c:line)if(c=='\n')c=' ';
 journal(line);
}
// A render pipeline descriptor in the bridge's form; false, with the error, for a function of another device.
static bool renderDescriptor(MTLRenderPipelineDescriptor *d,NmbRenderPipelineDescriptor *p,NSError **error) {
 if(![(id)d.vertexFunction isKindOfClass:[NBFunction class]] || (d.fragmentFunction && ![(id)d.fragmentFunction isKindOfClass:[NBFunction class]])) {
  if(error)*error=nbError(@"foreign function");return false;
 }
 p->vertex=[(NBFunction *)d.vertexFunction handle];p->fragment=d.fragmentFunction?[(NBFunction *)d.fragmentFunction handle]:nullptr;
 for(unsigned i=0;i<8;i++) {
  MTLRenderPipelineColorAttachmentDescriptor *a=d.colorAttachments[i];
  p->colors[i]={(uint64_t)a.pixelFormat,(uint64_t)a.writeMask,(uint64_t)a.blendingEnabled,(uint64_t)a.sourceRGBBlendFactor,(uint64_t)a.destinationRGBBlendFactor,
      (uint64_t)a.rgbBlendOperation,(uint64_t)a.sourceAlphaBlendFactor,(uint64_t)a.destinationAlphaBlendFactor,(uint64_t)a.alphaBlendOperation};
 }
 p->depth_format=d.depthAttachmentPixelFormat;p->stencil_format=d.stencilAttachmentPixelFormat;p->samples=d.rasterSampleCount;
 p->topology=d.inputPrimitiveTopology;p->rasterization=d.rasterizationEnabled;
 if(MTLVertexDescriptor *v=d.vertexDescriptor) {
  for(unsigned i=0;i<31;i++) {
   MTLVertexAttributeDescriptor *a=v.attributes[i];if(a.format==MTLVertexFormatInvalid)continue;
   p->vertex_inputs=1;p->attributes[i]={(uint64_t)a.format,a.offset,a.bufferIndex};
   if(a.bufferIndex<31){MTLVertexBufferLayoutDescriptor *l=v.layouts[a.bufferIndex];p->layouts[a.bufferIndex]={l.stride,(uint64_t)l.stepFunction,l.stepRate};}
  }
 }
 return true;
}

// ---- heaps ----
// Metal heaps over the runtime's: an automatic heap places each resource, a placement heap takes an offset. Resources made from one keep it
// alive (their `heap`); a heap's resources share its storage mode, CPU cache mode and (here) hazard tracking mode.
@interface NBHeap : NBObject
@property(nonatomic) NmbHeap *handle;
@property(nonatomic) MTLResourceOptions options;
@property(nonatomic) MTLHeapType heapType;
@end
@implementation NBHeap
- (void)dealloc {nmb_heap_release(_handle);}
- (NSUInteger)size {return nmb_heap_size(_handle);}
- (NSUInteger)usedSize {return nmb_heap_used_size(_handle);}
- (NSUInteger)currentAllocatedSize {return nmb_heap_allocated_size(_handle);}
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment {return nmb_heap_max_available_size(_handle,alignment);}
- (MTLResourceOptions)resourceOptions {return _options;}
- (MTLStorageMode)storageMode {return (MTLStorageMode)((_options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);}
- (MTLCPUCacheMode)cpuCacheMode {return (MTLCPUCacheMode)((_options&MTLResourceCPUCacheModeMask)>>MTLResourceCPUCacheModeShift);}
- (MTLHazardTrackingMode)hazardTrackingMode {return (MTLHazardTrackingMode)((_options&MTLResourceHazardTrackingModeMask)>>MTLResourceHazardTrackingModeShift);}
- (MTLHeapType)type {return _heapType;}
- (uint64_t)protectionOptions {return 0;}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
 const uint64_t answer=nmb_heap_set_purgeable_state(_handle,state);
 if(!answer)NBLOG(@"native-metal: heap setPurgeableState refused: %@",lastError());
 return (MTLPurgeableState)answer;
}
- (id<MTLBuffer>)bufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(uint64_t)offset {
 NmbBuffer *handle=nmb_heap_new_buffer(_handle,length,options,offset);
 if(!handle){NBLOG(@"native-metal: heap buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;buffer.parentHeap=(id<MTLHeap>)self;
 buffer.heapOffset=offset==UINT64_MAX?0:offset;return (id<MTLBuffer>)buffer;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {return [self bufferWithLength:length options:options offset:UINT64_MAX];}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset {
 return [self bufferWithLength:length options:options offset:offset];
}
- (id<MTLTexture>)textureWithDescriptor:(MTLTextureDescriptor *)d offset:(uint64_t)offset {
 NmbTextureDescriptor descriptor;if(!textureDescriptor(d,&descriptor))return nil;
 NmbTexture *handle=nmb_heap_new_texture(_handle,&descriptor,offset);
 if(!handle){NBLOG(@"native-metal: heap texture refused: %@",lastError());return nil;}
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;
 texture.parentHeap=(id<MTLHeap>)self;texture.heapOffset=offset==UINT64_MAX?0:offset;return (id<MTLTexture>)texture;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d {return [self textureWithDescriptor:d offset:UINT64_MAX];}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset {return [self textureWithDescriptor:d offset:offset];}
@end
// Apple's SPI resource groups name resources for cache hints (encodeCacheHintTag:/Finalize:); a group only keeps its resources alive.
@interface NBResourceGroup : NBObject
@property(nonatomic,strong) NSArray *resources;
@end
@implementation NBResourceGroup
@end

// Creation and archive population must use the same complete supported descriptor.
static bool computeDescriptor(MTLComputePipelineDescriptor *d,NmbComputePipelineDescriptor *p,NSError **error) {
 if(!d || ![(id)d.computeFunction isKindOfClass:[NBFunction class]]){if(error)*error=nbError(@"foreign compute function");return false;}
 // Metal may materialize empty stage/linked descriptors on access. Preserve the
 // default meaning while refusing state this frontend cannot yet represent.
 MTLStageInputOutputDescriptor *stage=d.stageInputDescriptor;
 bool empty=!stage || (stage.indexType==MTLIndexTypeUInt16 && stage.indexBufferIndex==0);
 for(NSUInteger index=0;stage && index<31;++index) {
  MTLAttributeDescriptor *a=stage.attributes[index];MTLBufferLayoutDescriptor *b=stage.layouts[index];
  empty=empty && a.format==MTLAttributeFormatInvalid && !a.offset && !a.bufferIndex && !b.stride &&
        b.stepFunction==MTLStepFunctionPerVertex && b.stepRate==1;
 }
 if(!empty){if(error)*error=nbError(@"compute stage inputs are not implemented");return false;}
 MTLLinkedFunctions *linked=d.linkedFunctions;
 if(linked.functions.count || linked.binaryFunctions.count || linked.privateFunctions.count || linked.groups.count ||
    d.preloadedLibraries.count || d.insertLibraries.count) {
  if(error)*error=nbError(@"compute linked/dynamic libraries are not implemented");return false;
 }
 p->function=[(NBFunction *)d.computeFunction handle];p->max_threads=d.maxTotalThreadsPerThreadgroup;
 p->multiple_of_execution_width=d.threadGroupSizeIsMultipleOfThreadExecutionWidth;p->indirect=d.supportIndirectCommandBuffers;
 p->max_call_stack_depth=d.maxCallStackDepth;p->adding_binary_functions=d.supportAddingBinaryFunctions;
 for(NSUInteger index=0;index<31;++index)p->mutability[index]=d.buffers[index].mutability;
 return true;
}

// ---- binary archives ----
@interface NBBinaryArchive : NBObject
@property(nonatomic) NmbBinaryArchive *handle;
@end
@implementation NBBinaryArchive
- (void)dealloc {nmb_binary_archive_release(_handle);}
- (NSUInteger)options {return 0;}
- (BOOL)addRenderPipelineFunctionsWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error {
 auto *p=new NmbRenderPipelineDescriptor();
 const bool ok=renderDescriptor(d,p,error) && nmb_binary_archive_add_render(_handle,p);delete p;
 if(!ok)return failWith<BOOL>(error,@"archive render pipeline",NO);
 if(error)*error=nil;return YES;
}
- (BOOL)addComputePipelineFunctionsWithDescriptor:(MTLComputePipelineDescriptor *)d error:(NSError **)error {
 NmbComputePipelineDescriptor p={};if(!computeDescriptor(d,&p,error))return NO;
 if(!nmb_binary_archive_add_compute_descriptor(_handle,&p))return failWith<BOOL>(error,@"archive compute pipeline",NO);
 if(error)*error=nil;return YES;
}
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error {
 if(!url.isFileURL){if(error)*error=nbError(@"a file URL is required");return NO;}
 if(!nmb_binary_archive_serialize(_handle,url.fileSystemRepresentation))return failWith<BOOL>(error,@"archive serialize",NO);
 if(error)*error=nil;return YES;
}
@end

static bool pipelineArchives(NSArray *list,std::vector<NmbBinaryArchive *> &archives,NSError **error) {
 for(id archive in list) {
  if(![archive isKindOfClass:[NBBinaryArchive class]]){if(error)*error=nbError(@"foreign binary archive");return false;}
  archives.push_back([(NBBinaryArchive *)archive handle]);
 }
 return true;
}

@interface NBDeviceMethods : NSObject
@end
// Bytes of one texel of the uncompressed formats Core Animation and RenderBox use (4 for the rest).
static uint64_t sweetTexelBytes(MTLPixelFormat f) {
 switch((NSUInteger)f) {
 case 1: case 10: case 11: case 12: case 13: case 14: return 1;
 case 20: case 22: case 23: case 24: case 25: case 30: case 32: case 33: case 34: case 40: case 41: case 42: case 43: return 2;
 case 103: case 104: case 105: case 110: case 111: case 112: case 113: case 114: case 115: case 552: case 553: return 8;
 case 123: case 124: case 125: return 16;
 default: return 4;
 }
}
typedef struct {uint64_t w[2];} SweetWatermark;   /* AGXTextureLayout's {?=[2Q]} watermark */
// Block footprint and bytes of the compressed formats the A640 samples (ASTC LDR/sRGB, ETC2/EAC); false for the rest.
static bool sweetBlock(MTLPixelFormat f, uint32_t *bw, uint32_t *bh, uint32_t *bytes) {
 static const uint8_t astc[][2] = {{4,4},{5,4},{5,5},{6,5},{6,6},{0,0},{8,5},{8,6},{8,8},{10,5},{10,6},{10,8},{10,10},{12,10},{12,12}};
 const NSUInteger n = (NSUInteger)f;
 if((n >= 186 && n <= 200) || (n >= 204 && n <= 218)) {
  const NSUInteger i = n >= 204 ? n - 204 : n - 186;
  if(!astc[i][0]) return false;
  *bw = astc[i][0]; *bh = astc[i][1]; *bytes = 16; return true;
 }
 switch(n) {
 case 170: case 172: case 180: case 181: case 182: case 183: *bw = 4; *bh = 4; *bytes = 8; return true;   /* EAC R11, ETC2 RGB8(A1) */
 case 174: case 176: case 178: case 179: *bw = 4; *bh = 4; *bytes = 16; return true;                          /* EAC RG11, RGBA8 */
 default: return false;
 }
}
// Keeps a no-copy texture's memory owner until the texture goes (its deallocator runs then).
@interface SweetMemoryOwner : NSObject
@property(nonatomic,copy) void (^deallocator)(void *,NSUInteger);
@property(nonatomic) void *bytes;
@property(nonatomic) NSUInteger length;
@end
@implementation SweetMemoryOwner
- (void)dealloc {if(_deallocator)_deallocator(_bytes,_length);}
@end
static char sweetMemoryOwnerKey;
// SweetMetal2's MTLTextureLayout (Metal SPI: AGXTextureLayout's protocol on Apple's GPUs): a linear layout of `row`-byte rows.
@interface SweetTextureLayout : NSObject
- (instancetype)initWithRow:(uint64_t)row height:(uint64_t)height texel:(uint64_t)texel;
- (instancetype)initWithBlocks:(uint32_t)bw by:(uint32_t)bh bytes:(uint32_t)bytes width:(uint64_t)width height:(uint64_t)height;
@end
@implementation SweetTextureLayout {
 uint64_t _row,_height,_texel;
 uint32_t _bw,_bh;     /* block footprint (1x1 uncompressed); _height and _texel count block rows and block bytes */
}
- (instancetype)initWithRow:(uint64_t)row height:(uint64_t)height texel:(uint64_t)texel {
 if((self=[super init])){_row=row;_height=height;_texel=texel?texel:4;_bw=_bh=1;}
 return self;
}
- (instancetype)initWithBlocks:(uint32_t)bw by:(uint32_t)bh bytes:(uint32_t)bytes width:(uint64_t)width height:(uint64_t)height {
 if((self=[super init])){_bw=bw;_bh=bh;_texel=bytes;_row=(width+bw-1)/bw*bytes;_height=(height+bh-1)/bh;}
 return self;
}
- (NSUInteger)size {const uint64_t page=(uint64_t)getpagesize();return (NSUInteger)((_row*_height+page-1)&~(page-1));}
- (NSUInteger)alignment {return (NSUInteger)getpagesize();}
- (MTLSize)copyGranularity {return MTLSizeMake(_bw,_bh,1);}
- (SweetWatermark)watermark {SweetWatermark none={{0,0}};return none;}
- (void)initializeTextureMemory:(void *)memory {(void)memory;}
- (void)finalizeTextureMemory:(void *)memory {(void)memory;}
- (void)copyFromLinearBytes:(const void *)src linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)srcRow linearBytesPerImage:(NSUInteger)image
            toTextureMemory:(void *)dst textureSlice:(NSUInteger)slice textureLevel:(NSUInteger)level textureRegion:(MTLRegion)r {
 (void)image;if(slice || level)return;
 const NSUInteger x0=r.origin.x/_bw,y0=r.origin.y/_bh,w=(r.size.width+_bw-1)/_bw,h=(r.size.height+_bh-1)/_bh;
 for(NSUInteger y=0;y<h && y0+y<_height;y++)
  memcpy((uint8_t *)dst+(y0+y)*_row+x0*_texel,(const uint8_t *)src+offset+y*srcRow,w*_texel);
}
- (void)copyFromTextureMemory:(const void *)src textureSlice:(NSUInteger)slice textureLevel:(NSUInteger)level textureRegion:(MTLRegion)r
              toLinearBytes:(void *)dst linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)dstRow linearBytesPerImage:(NSUInteger)image {
 (void)image;if(slice || level)return;
 const NSUInteger x0=r.origin.x/_bw,y0=r.origin.y/_bh,w=(r.size.width+_bw-1)/_bw,h=(r.size.height+_bh-1)/_bh;
 for(NSUInteger y=0;y<h && y0+y<_height;y++)
  memcpy((uint8_t *)dst+offset+y*dstRow,(const uint8_t *)src+(y0+y)*_row+x0*_texel,w*_texel);
}
@end
@implementation NBDeviceMethods
- (NSString *)name {return gName;}
- (uint64_t)registryID {return gRegistryID;}
- (NSUInteger)maxBufferLength {return nmb_device_max_buffer_length(gDevice);}
- (BOOL)hasUnifiedMemory {return YES;}
- (BOOL)isLowPower {return NO;}
- (BOOL)isRemovable {return NO;}
- (BOOL)isHeadless {return NO;}
// supportsFamily: and the other queries the runtime answers are installed from it (installAnswers); supportsFamily: also answers the target
// hardware's families (the bridge's TARGET_FAMILIES, journaled with their waived rows as F lines). No legacy feature set is claimed: the
// base implementation reads Apple tables this device does not have.
- (BOOL)supportsFeatureSet:(MTLFeatureSet)set {(void)set;return NO;}
// The original discovery (_MTLAddDevice) runs these four on every device it registers. The target's own versions fill the base class's limits
// and feature tables from a hardware profile (`featureProfile`, `indirectArgumentBufferCapabilities`, a table of Apple GPUs) that this device
// has not got: running them would claim an Apple GPU's capabilities. They are empty here (initLimits fills only the runtime's measured 2D
// texture limits), so a limit or feature the runtime measured is answered by this file's own answers (installAnswers) and any other stays the
// base class's neutral 0/NO. Nothing is claimed that nothing measured.
- (void)initLimits {
 // _MTLDevice keeps its limits struct at +8; maxTextureWidth2D/Height2D are the
 // two uint32 fields at +0x84/+0x88. The base implementation would fill these
 // from an Apple GPU profile this device has not got. PhotosUICore reads them to
 // size its redraw context: zero makes it redraw a 1x1 transparent image at 0x0
 // and assert in PXGCreateContext. 16384 is the runtime's measured 2D limit
 // (private_properties.rs, MaxTextureWidth2D/Height2D).
 uint32_t *limits = (uint32_t *)((uintptr_t)(__bridge void *)self + 8);
 limits[0x84 / 4] = 16384;
 limits[0x88 / 4] = 16384;
}
- (void)initFeatureQueries {}
- (void)initGPUFamilySupport {}
- (void)initWorkarounds {}
- (NSString *)productName {return gName;}
- (NSString *)vendorName {char name[64]={};nmb_device_vendor_name(gDevice,name,sizeof name);return [NSString stringWithUTF8String:name];}
- (MTLSize)maxThreadsPerThreadgroup {
 uint64_t s[3]={};if(!nmb_device_max_threads_per_threadgroup(gDevice,s))NBLOG(@"native-metal: maxThreadsPerThreadgroup: %@",lastError());
 return MTLSizeMake(s[0],s[1],s[2]);
}
- (void)doesNotRecognizeSelector:(SEL)selector {
 if(gMissing)gMissing("NativeBridgeMetalDevice",sel_getName(selector));
 noteProblem([NSString stringWithFormat:@"missing device %s",sel_getName(selector)]);
 [super doesNotRecognizeSelector:selector];
}
- (id<MTLEvent>)newEvent {
 NmbEvent *handle=nmb_event_new(gDevice,false);if(!handle)return nil;
 NBEvent *event=[NBEvent new];event.handle=handle;return (id<MTLEvent>)event;
}
- (id<MTLSharedEvent>)newSharedEvent {
 NmbEvent *handle=nmb_event_new(gDevice,true);if(!handle)return nil;
 NBSharedEvent *event=[NBSharedEvent new];event.handle=handle;return (id<MTLSharedEvent>)event;
}
- (id<MTLFence>)newFence {
 NmbFence *handle=nmb_fence_new(gDevice);if(!handle)return nil;
 NBFence *fence=[NBFence new];fence.handle=handle;return (id<MTLFence>)fence;
}
- (id<MTLCommandQueue>)newCommandQueue {
 NmbQueue *handle=nmb_queue_new(gDevice);if(!handle)return nil;
 NBQueue *queue=[NBQueue new];queue.handle=handle;return (id<MTLCommandQueue>)queue;
}
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)d {
 if(!d)return nil;
 NmbHeap *handle=nmb_heap_new(gDevice,d.type,d.size,(uint64_t)d.resourceOptions);
 if(!handle){NBLOG(@"native-metal: heap refused: %@",lastError());return nil;}
 NBHeap *heap=[NBHeap new];heap.handle=handle;heap.options=d.resourceOptions;heap.heapType=d.type;return (id<MTLHeap>)heap;
}
- (id)newResourceGroupFromResources:(const id __unsafe_unretained [])resources count:(NSUInteger)count {
 NBResourceGroup *group=[NBResourceGroup new];
 NSMutableArray *held=[NSMutableArray arrayWithCapacity:count];
 for(NSUInteger i=0;i<count;i++)if(resources[i])[held addObject:resources[i]];
 group.resources=held;return group;
}
// SweetMetal2: a texture over raw memory, and the layout object for such memory (MTLTextureLayout SPI), in one linear layout of
// our choosing that both answer alike: rows of the runtime's required linear pitch, level 0 of a 2D texture, page-aligned
// memory (it is imported, not copied). Clients ask the layout for size and alignment, allocate, then wrap the memory
// (RenderBox's drawables; without these: "RBDisplayList: no drawable" and blank widgets). A caller that never asked
// gets the pitch its length implies where the required one does not fit.
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length descriptor:(MTLTextureDescriptor *)d deallocator:(void (^)(void *,NSUInteger))deallocator {
 const size_t page=(size_t)getpagesize();
 if(!bytes || !d || !length || ((uintptr_t)bytes&(page-1)) || d.textureType!=MTLTextureType2D || d.mipmapLevelCount>1 || d.arrayLength>1 || d.sampleCount>1){
  NBLOG(@"native-metal: newTextureWithBytesNoCopy refused (%p %lu type %lu levels %lu)",bytes,(unsigned long)length,(unsigned long)d.textureType,(unsigned long)d.mipmapLevelCount);
  return nil;
 }
 uint32_t bw=0,bh=0,bb=0;
 if(sweetBlock(d.pixelFormat,&bw,&bh,&bb)) {
  /* compressed: no linear texture of it exists, so a texture of its own, filled from the caller's blocks (packed rows) */
  const NSUInteger row=(d.width+bw-1)/bw*bb,rows=(d.height+bh-1)/bh;
  if(row*rows>length){NBLOG(@"native-metal: newTextureWithBytesNoCopy: %lux%lu fmt %lu needs %lu bytes, has %lu",(unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.pixelFormat,(unsigned long)(row*rows),(unsigned long)length);return nil;}
  MTLTextureDescriptor *own=[d copy];
  own.storageMode=MTLStorageModeShared;
  id<MTLTexture> texture=[(id<MTLDevice>)self newTextureWithDescriptor:own];
  if(!texture)return nil;
  [texture replaceRegion:MTLRegionMake2D(0,0,d.width,d.height) mipmapLevel:0 withBytes:bytes bytesPerRow:row];
  SweetMemoryOwner *owner=[SweetMemoryOwner new];owner.deallocator=deallocator;owner.bytes=bytes;owner.length=length;
  objc_setAssociatedObject(texture,&sweetMemoryOwnerKey,owner,OBJC_ASSOCIATION_RETAIN);
  return texture;
 }
 uint64_t row=nmb_device_linear_bytes_per_row(gDevice,d.pixelFormat,d.width);
 if(row && row*d.height>length && length%d.height==0)row=length/d.height;
 if(!row || row*d.height>length){NBLOG(@"native-metal: newTextureWithBytesNoCopy: %lux%lu fmt %lu does not fit %lu bytes",(unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.pixelFormat,(unsigned long)length);return nil;}
 id<MTLBuffer> buffer=[(id<MTLDevice>)self newBufferWithBytesNoCopy:bytes length:(length+page-1)&~(page-1) options:MTLResourceStorageModeShared deallocator:deallocator];
 if(!buffer)return nil;
 return (id<MTLTexture>)textureOnBuffer((NBBuffer *)buffer,d,0,row,false);
}
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)d isHeapOrBufferBacked:(BOOL)backed {
 (void)backed;
 if(!d || d.textureType!=MTLTextureType2D || d.mipmapLevelCount>1 || d.arrayLength>1 || d.sampleCount>1){
  NBLOG(@"native-metal: newTextureLayoutWithDescriptor refused (type %lu levels %lu)",(unsigned long)d.textureType,(unsigned long)d.mipmapLevelCount);
  return nil;
 }
 uint32_t bw=0,bh=0,bb=0;
 if(sweetBlock(d.pixelFormat,&bw,&bh,&bb))
  return [[SweetTextureLayout alloc] initWithBlocks:bw by:bh bytes:bb width:d.width height:d.height];
 const uint64_t row=nmb_device_linear_bytes_per_row(gDevice,d.pixelFormat,d.width);
 if(!row){NBLOG(@"native-metal: newTextureLayoutWithDescriptor: no linear pitch for fmt %lu: %@",(unsigned long)d.pixelFormat,lastError());return nil;}
 return [[SweetTextureLayout alloc] initWithRow:row height:d.height texel:sweetTexelBytes(d.pixelFormat)];
}
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count {(void)count;return [(id<MTLDevice>)self newCommandQueue];}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
 NmbBuffer *handle=nmb_buffer_new(gDevice,length,options,nullptr);
 if(!handle){NBLOG(@"native-metal: buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;return (id<MTLBuffer>)buffer;
}
- (id<MTLBuffer>)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length options:(MTLResourceOptions)options {
 if(!bytes)return nil;
 NmbBuffer *handle=nmb_buffer_new(gDevice,length,options,bytes);
 if(!handle){NBLOG(@"native-metal: buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;return (id<MTLBuffer>)buffer;
}
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options deallocator:(void (^)(void *,NSUInteger))deallocator {
 NmbBuffer *handle=nmb_buffer_new_no_copy(gDevice,pointer,length,options);
 if(!handle){NBLOG(@"native-metal: no-copy buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;
 buffer.wrapped=pointer;buffer.deallocator=deallocator;
 return (id<MTLBuffer>)buffer;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d {
 NmbTextureDescriptor descriptor;if(!textureDescriptor(d,&descriptor))return nil;
 const NmbTextureDescriptor original=descriptor;
 const bool memoryless=memorylessMultisampleDescriptor(d,&descriptor);
 if(d.sampleCount>1 && gMultisampleLogs++<12) {
  const unsigned storage=(unsigned)((original.options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);
  NBLOG(@"native-metal: multisample texture %lux%lu type %lu samples %lu usage %llu storage %u%s",
        (unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.textureType,(unsigned long)d.sampleCount,
        (unsigned long long)d.usage,storage,memoryless?" -> memoryless":"");
 }
 NmbTexture *handle=nmb_texture_new(gDevice,&descriptor);noteFormat((uint32_t)descriptor.format,handle!=nullptr);
 if(!handle){NBLOG(@"native-metal: texture refused: %@",lastError());return nil;}
 NBTexture *texture=[NBTexture new];texture.handle=handle;
 // The app sees the descriptor it asked for; only the runtime's image is memoryless.
 if(memoryless)texture.descriptor=original;
 else {nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;}
 return (id<MTLTexture>)texture;
}
// The surface's pages are the texels: its mapping in this process is imported without a copy (pinned by the kernel, mapped into the GPU's
// 4 KiB context by Turnip), so every process that imports the surface renders and samples the same memory.
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane {
 if(!surface || !d || plane || IOSurfaceGetPlaneCount(surface))return nil;
 if(gSurfaceImportLogs++<4)NBLOG(@"native-metal: drawable surface %u %zux%zu row %zu format %lu usage %llu storage %lu",
     IOSurfaceGetID(surface),IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface),IOSurfaceGetBytesPerRow(surface),
     (unsigned long)d.pixelFormat,(unsigned long long)d.usage,(unsigned long)d.storageMode);
 // backboardd's display targets: the window server composites every app layer into one of these and
 // the display engine scans it out. Their contents separate a compositor failure from a scanout one.
 // There can be several (double/triple buffered), so keep the first four and probe each in telemetry.
 if(d.pixelFormat==MTLPixelFormatBGRA8Unorm &&
    d.usage==(MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget) &&
    IOSurfaceGetWidth(surface)==1125 && IOSurfaceGetHeight(surface)==2436) {
  std::lock_guard<std::mutex> lock(gDisplaySurfaceLock);
  bool seen=false;
  for(unsigned i=0;i<gDisplaySurfaceCount;i++)if(gDisplaySurfaces[i]==surface)seen=true;
  if(!seen && gDisplaySurfaceCount<4) {
   gDisplaySurfaces[gDisplaySurfaceCount++]=(IOSurfaceRef)CFRetain(surface);
   NBLOG(@"native-metal: display surface %u %zux%zu row %zu",IOSurfaceGetID(surface),
         IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface),IOSurfaceGetBytesPerRow(surface));
  }
 }
 // The app presents an sRGB 1125x2436 drawable; backboardd importing that surface is the
 // compositor receiving the frame, so this line separates a lost handoff from a lost sample.
 // Only the compositor gets the line: in the app this is the drawable's own import, before any
 // render, and sampling it there would perturb the frame.
 const bool compositor=!strcmp(getprogname(),"backboardd");
 if(compositor && d.pixelFormat==MTLPixelFormatBGRA8Unorm_sRGB &&
    IOSurfaceGetWidth(surface)==1125 && IOSurfaceGetHeight(surface)==2436) {
  static std::atomic<uint64_t> drawableImports;
  const uint64_t imports=drawableImports.fetch_add(1);
  if(imports<8 || imports%60==59) {
   double mean[3]={-1,-1,-1};
   surfaceMean(surface,mean);
   NBLOG(@"native-metal: compositor drawable surface %u %zux%zu row %zu usage %llu storage %lu mean %.1f %.1f %.1f",
         IOSurfaceGetID(surface),IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface),
         IOSurfaceGetBytesPerRow(surface),(unsigned long long)d.usage,(unsigned long)d.storageMode,
         mean[0],mean[1],mean[2]);
  }
 }
 // Any other 1125x2436 import is still the compositor receiving a full-size frame; a different
 // format or usage (e.g. the drawable at format 81, usage 0) would otherwise be invisible here.
 if(compositor && IOSurfaceGetWidth(surface)==1125 && IOSurfaceGetHeight(surface)==2436 &&
    !(d.pixelFormat==MTLPixelFormatBGRA8Unorm && d.usage==(MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget))) {
  static std::atomic<uint64_t> otherImports;
  const uint64_t imports=otherImports.fetch_add(1);
  if(imports<16 || imports%120==119) {
   double mean[3]={-1,-1,-1};
   surfaceMean(surface,mean);
   NBLOG(@"native-metal: compositor import %llu id %u %zux%zu row %zu format %lu usage %llu storage %lu mean %.1f %.1f %.1f",
         (unsigned long long)imports,IOSurfaceGetID(surface),IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface),
         IOSurfaceGetBytesPerRow(surface),(unsigned long)d.pixelFormat,(unsigned long long)d.usage,
         (unsigned long)d.storageMode,mean[0],mean[1],mean[2]);
  }
  // This is the first full-size frame the compositor has received: start the targeted pass and
  // draw logs now instead of spending their budget on SpringBoard's startup frames.
  gCompositorMapsImported.store(true);
 }
 void *base=IOSurfaceGetBaseAddress(surface);const size_t page=(size_t)getpagesize(),allocation=IOSurfaceGetAllocSize(surface);
 if(!page || (page&(page-1)) || !base || ((uintptr_t)base&(page-1)) || !allocation || allocation>SIZE_MAX-(page-1))return nil;
 const size_t bytes=(allocation+page-1)&~(page-1);
 NBBuffer *buffer=surfaceBuffer(surface,base,bytes);if(!buffer)return nil;
 NBTexture *texture=textureOnBuffer(buffer,d,0,IOSurfaceGetBytesPerRow(surface),true);if(!texture)return nil;
 texture.surface=(IOSurfaceRef)CFRetain(surface);return (id<MTLTexture>)texture;
}
- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error {
 const void *bytes=nullptr;size_t size=0;dispatch_data_t mapped=dispatch_data_create_map(data,&bytes,&size);
 const uint64_t libraryBegan=nowUs();
 NmbLibrary *handle=nmb_library_new(gDevice,bytes,size,false);(void)mapped;gTimeLibrary.add(libraryBegan);
 if(!handle)return failWith<id<MTLLibrary>>(error,@"library",nil);
 NBLibrary *library=[NBLibrary new];library.handle=handle;if(error)*error=nil;return (id<MTLLibrary>)library;
}
- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)error {
 NSData *bytes=path?[NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:error]:nil;if(!bytes)return nil;
 const uint64_t libraryBegan=nowUs();
 NmbLibrary *handle=nmb_library_new(gDevice,bytes.bytes,bytes.length,false);gTimeLibrary.add(libraryBegan);
 if(!handle)return failWith<id<MTLLibrary>>(error,@"library",nil);
 NBLibrary *library=[NBLibrary new];library.handle=handle;if(error)*error=nil;return (id<MTLLibrary>)library;
}
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error {
 if(!url.isFileURL){if(error)*error=nbError(@"a file URL is required");return nil;}
 return [(id<MTLDevice>)self newLibraryWithFile:url.path error:error];
}
- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error {
 NSURL *url=[bundle URLForResource:@"default" withExtension:@"metallib"];
 if(!url){if(error)*error=nbError(@"the bundle has no default.metallib");return nil;}
 return [(id<MTLDevice>)self newLibraryWithURL:url error:error];
}
- (id<MTLLibrary>)newDefaultLibrary {return [(id<MTLDevice>)self newDefaultLibraryWithBundle:[NSBundle mainBundle] error:nil];}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function error:(NSError **)error {
 return [(id<MTLDevice>)self newComputePipelineStateWithFunction:function options:MTLPipelineOptionNone reflection:nil error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function options:(MTLPipelineOption)options
                                                         reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)error {
 if(reflection)*reflection=nil;
 if(![(id)function isKindOfClass:[NBFunction class]]){if(error)*error=nbError(@"foreign function");return nil;}
 const NmbPipelineOptions creation={(uint64_t)options,nullptr,0};
 const uint64_t pipelineBegan=nowUs();
 NmbComputePipeline *handle=nmb_compute_pipeline_new_with_options(gDevice,[(NBFunction *)function handle],&creation);gTimePipeline.add(pipelineBegan);
 if(!handle)return failWith<id<MTLComputePipelineState>>(error,@"compute pipeline",nil);
 NBComputePipeline *state=[NBComputePipeline new];state.handle=handle;gPipelines++;if(error)*error=nil;return (id<MTLComputePipelineState>)state;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)options
                                                       reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)error {
 if(reflection)*reflection=nil;
 NmbComputePipelineDescriptor p={};if(!computeDescriptor(d,&p,error))return nil;
 std::vector<NmbBinaryArchive *> archives;
 if(!pipelineArchives(d.binaryArchives,archives,error))return nil;
 const NmbPipelineOptions creation={(uint64_t)options,archives.data(),archives.size()};
 const uint64_t pipelineBegan=nowUs();
 NmbComputePipeline *handle=nmb_compute_pipeline_new_with_descriptor(gDevice,&p,&creation);gTimePipeline.add(pipelineBegan);
 if(!handle)return failWith<id<MTLComputePipelineState>>(error,@"compute pipeline",nil);
 NBComputePipeline *state=[NBComputePipeline new];state.handle=handle;state.label=d.label;gPipelines++;
 if(error)*error=nil;return (id<MTLComputePipelineState>)state;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error {
 return [(id<MTLDevice>)self newRenderPipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:nil error:error];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)options
                                                        reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection error:(NSError **)error {
 if(reflection)*reflection=nil;
 auto *p=new NmbRenderPipelineDescriptor();
 if(!renderDescriptor(d,p,error)){delete p;return nil;}
 std::vector<NmbBinaryArchive *> archives;
 if(!pipelineArchives(d.binaryArchives,archives,error)){delete p;return nil;}
 const NmbPipelineOptions creation={(uint64_t)options,archives.data(),archives.size()};
 const uint64_t pipelineBegan=nowUs();const NBCost costBegan=NBCost::now();
 NmbRenderPipeline *handle=nmb_render_pipeline_new_with_options(gDevice,p,&creation);delete p;gTimePipeline.add(pipelineBegan);
 journalRenderPipeline(d,pipelineBegan,handle?nullptr:nmb_last_error(),gJournalPath.empty()?std::string():NBCost::now().since(costBegan),handle);
 if(!handle)return failWith<id<MTLRenderPipelineState>>(error,@"render pipeline",nil);
 NBRenderPipeline *state=[NBRenderPipeline new];state.handle=handle;
 // The diagnostic strings cost an allocation per pipeline; keep them only for the run that reads
 // them. The map pipeline is created long before the map draw, so the env is already loaded.
 const char *mapDiag=getenv("SWEETMTL_MAPDIAG");
 if(mapDiag && *mapDiag && *mapDiag!='0') {
  NBFunction *vertex=[(id)d.vertexFunction isKindOfClass:[NBFunction class]]?(NBFunction *)d.vertexFunction:nil;
  NBFunction *fragment=[(id)d.fragmentFunction isKindOfClass:[NBFunction class]]?(NBFunction *)d.fragmentFunction:nil;
  state.vertexName=vertex.name;
  state.fragmentName=fragment?fragment.name:nil;
  state.vertexConstants=vertex?[NSString stringWithUTF8String:vertex.constantsText.c_str()]:nil;
  state.fragmentConstants=fragment?[NSString stringWithUTF8String:fragment.constantsText.c_str()]:nil;
  NSMutableString *descriptor=[NSMutableString string];
  MTLVertexDescriptor *v=d.vertexDescriptor;
  if(v)for(unsigned i=0;i<31;i++) {
   MTLVertexAttributeDescriptor *a=v.attributes[i];if(a.format==MTLVertexFormatInvalid)continue;
   MTLVertexBufferLayoutDescriptor *l=v.layouts[a.bufferIndex<31?a.bufferIndex:0];
   [descriptor appendFormat:@"a%u=%lu:%lu:%lu:%lu:%lu:%lu ",i,(unsigned long)a.format,(unsigned long)a.offset,
    (unsigned long)a.bufferIndex,(unsigned long)l.stride,(unsigned long)l.stepFunction,(unsigned long)l.stepRate];
  }
  state.vertexDescriptorText=descriptor;
  NSMutableString *colors=[NSMutableString string];
  for(unsigned i=0;i<8;i++) {
   MTLRenderPipelineColorAttachmentDescriptor *a=d.colorAttachments[i];if(a.pixelFormat==MTLPixelFormatInvalid)continue;
   [colors appendFormat:@"c%u=%lu:%lu:%d:%lu:%lu ",i,(unsigned long)a.pixelFormat,(unsigned long)a.writeMask,
    (int)a.blendingEnabled,(unsigned long)a.sourceRGBBlendFactor,(unsigned long)a.destinationRGBBlendFactor];
  }
  state.colorAttachmentText=colors;
 }
 gPipelines++;if(error)*error=nil;return (id<MTLRenderPipelineState>)state;
}
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)d error:(NSError **)error {
 if(d.url && !d.url.isFileURL){if(error)*error=nbError(@"a file URL is required");return nil;}
 NmbBinaryArchive *handle=nmb_binary_archive_new(gDevice,d.url?d.url.fileSystemRepresentation:nullptr);
 if(!handle)return failWith<id<MTLBinaryArchive>>(error,@"binary archive",nil);
 NBBinaryArchive *archive=[NBBinaryArchive new];archive.handle=handle;if(error)*error=nil;return (id<MTLBinaryArchive>)archive;
}
- (NSUInteger)requiredLinearTextureBytesPerRowForDescriptor:(MTLTextureDescriptor *)d {
 const uint64_t row=nmb_device_linear_bytes_per_row(gDevice,d.pixelFormat,d.width);
 if(!row)NBLOG(@"native-metal: requiredLinearTextureBytesPerRow: %@",lastError());
 return row;
}
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d {
 NmbSamplerDescriptor s={(uint64_t)d.minFilter,(uint64_t)d.magFilter,(uint64_t)d.mipFilter,(uint64_t)d.sAddressMode,(uint64_t)d.tAddressMode,(uint64_t)d.rAddressMode,
     (uint64_t)d.borderColor,(uint64_t)d.normalizedCoordinates,d.maxAnisotropy,(uint64_t)d.compareFunction,(uint64_t)d.lodAverage,d.lodMinClamp,d.lodMaxClamp};
 NmbSampler *handle=nmb_sampler_new(gDevice,&s);
 if(!handle){NBLOG(@"native-metal: sampler refused: %@",lastError());return nil;}
 NBSampler *sampler=[NBSampler new];sampler.handle=handle;
 sampler.minFilter=d.minFilter;sampler.magFilter=d.magFilter;sampler.mipFilter=d.mipFilter;
 sampler.sAddress=d.sAddressMode;sampler.tAddress=d.tAddressMode;sampler.rAddress=d.rAddressMode;
 sampler.borderColor=d.borderColor;sampler.normalizedCoordinates=d.normalizedCoordinates;
 sampler.compareFunction=d.compareFunction;sampler.lodMinClamp=d.lodMinClamp;sampler.lodMaxClamp=d.lodMaxClamp;
 return (id<MTLSamplerState>)sampler;
}
- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)d {
 auto face=[](MTLStencilDescriptor *s)->NmbStencil {
  return {(uint64_t)s.stencilCompareFunction,(uint64_t)s.stencilFailureOperation,(uint64_t)s.depthFailureOperation,(uint64_t)s.depthStencilPassOperation,s.readMask,s.writeMask};
 };
 NmbDepthStencilDescriptor s={(uint64_t)d.depthCompareFunction,(uint64_t)d.depthWriteEnabled,face(d.frontFaceStencil),face(d.backFaceStencil)};
 NmbDepthStencil *handle=nmb_depth_stencil_new(gDevice,&s);
 if(!handle){NBLOG(@"native-metal: depth/stencil state refused: %@",lastError());return nil;}
 NBDepthStencil *state=[NBDepthStencil new];state.handle=handle;return (id<MTLDepthStencilState>)state;
}
@end

// The device queries the runtime answers (nmb_device_answer_selector), as methods of the device class. One without an argument is read once
// and installed only where the device has an answer of its own; one with an argument asks the runtime each call, and a refusal answers 0/NO
// with the reason logged.
static std::unordered_map<SEL,uint64_t> gAnswers;
static NSUInteger countAnswer(id,SEL cmd) {return (NSUInteger)gAnswers.at(cmd);}
static BOOL flagAnswer(id,SEL cmd) {return gAnswers.at(cmd)!=0;}
static uint64_t askAnswer(SEL cmd,NSUInteger arg) {
 uint64_t value=0;
 if(!nmb_device_answer(gDevice,sel_getName(cmd),arg,&value)){NBLOG(@"native-metal: %s(%lu): %@",sel_getName(cmd),(unsigned long)arg,lastError());return 0;}
 return value;
}
static NSUInteger countArgAnswer(id,SEL cmd,NSUInteger arg) {return (NSUInteger)askAnswer(cmd,arg);}
static BOOL flagArgAnswer(id,SEL cmd,NSUInteger arg) {return askAnswer(cmd,arg)!=0;}
static void installAnswers(Class cls) {
 uint32_t kind=0;
 for(size_t i=0;const char *name=nmb_device_answer_selector(i,&kind);i++) {
  SEL sel=sel_registerName(name);uint64_t value=0;
  switch(kind) {
  case NMB_ANSWER_COUNT: case NMB_ANSWER_FLAG:
   if(!nmb_device_answer(gDevice,name,0,&value)){NBLOG(@"native-metal: no device answer: %@",lastError());continue;}
   // Extended-range 10-bit (XR10) framebuffers are withheld: this display chain presents 8-bit BGRX scanout only. The render server picks its
   // wide-gamut 64-bit (and Apple-compressed) framebuffer when a device offers them, and the display driver could not show it (int-089: the
   // swap's surface was '&w4a', 8 bytes per pixel, and every swap was refused).
   if(!strcmp(name,"supportsExtendedXR10Formats"))value=0;
   gAnswers[sel]=value;
   class_addMethod(cls,sel,kind==NMB_ANSWER_COUNT?(IMP)countAnswer:(IMP)flagAnswer,kind==NMB_ANSWER_COUNT?"Q16@0:8":"B16@0:8");
   break;
  case NMB_ANSWER_COUNT_ARG: class_addMethod(cls,sel,(IMP)countArgAnswer,"Q24@0:8Q16");break;
  case NMB_ANSWER_FLAG_ARG: class_addMethod(cls,sel,(IMP)flagArgAnswer,"B24@0:8Q16");break;
  }
 }
}

// The target's Metal validation asks each object it stores whether it conforms to the public protocol
// (NSLog "buffer is not a MTLBuffer.", "vertexFunction is not a MTLFunction."). Conformance only answers
// conformsToProtocol:; methods are still looked up one by one, and optional methods still answer
// respondsToSelector:, so this changes no dispatch. Protocol names are looked up at runtime so the file
// still builds against an SDK that predates one of them.
static void adoptMetalProtocols(void) {
 static const struct {Class cls;const char *name;} rows[]={
  {[NBBuffer class],"MTLBuffer"},{[NBTexture class],"MTLTexture"},
  {[NBLibrary class],"MTLLibrary"},{[NBFunction class],"MTLFunction"},
  {[NBComputePipeline class],"MTLComputePipelineState"},{[NBRenderPipeline class],"MTLRenderPipelineState"},
  {[NBSampler class],"MTLSamplerState"},{[NBDepthStencil class],"MTLDepthStencilState"},
  {[NBEvent class],"MTLEvent"},{[NBSharedEvent class],"MTLSharedEvent"},{[NBFence class],"MTLFence"},
  {[NBQueue class],"MTLCommandQueue"},{[NBCommandBuffer class],"MTLCommandBuffer"},
  {[NBEncoder class],"MTLCommandEncoder"},{[NBComputeEncoder class],"MTLComputeCommandEncoder"},
  {[NBRenderEncoder class],"MTLRenderCommandEncoder"},{[NBBlitEncoder class],"MTLBlitCommandEncoder"},
  {[NBHeap class],"MTLHeap"},{[NBBinaryArchive class],"MTLBinaryArchive"},
 };
 unsigned adopted=0,missing=0;
 for(auto &row:rows) {
  Protocol *p=objc_getProtocol(row.name);
  if(!p){missing++;continue;}
  class_addProtocol(row.cls,p);adopted++;
 }
 NBLOG(@"native-metal: Metal protocols adopted %u, missing %u",adopted,missing);
}

// QuartzCore's drawable can be presented directly ([drawable present]) rather than through the command buffer.
// Log the first direct presents with the surface they carry: the phone log then says which path the app takes
// and whether it presents the same surface the resolve probe reads. The wrappers call the original methods.
static IMP gOriginalDrawablePresent,gOriginalDrawablePresentAtTime,gOriginalDrawablePresentAfterMinimumDuration;
static std::atomic<uint64_t> gDirectPresents;
static IOSurfaceRef drawableSurface(id drawable) {
 id texture=[(id)drawable texture];   // CAMetalDrawable's texture, not in the MTLDrawable protocol
 if(![texture isKindOfClass:[NBTexture class]])return nil;
 return ((NBTexture *)texture).surface;
}
static uint32_t drawableSurfaceID(id drawable) {
 IOSurfaceRef surface=drawableSurface(drawable);
 return surface?IOSurfaceGetID(surface):0;
}
// The drawable's layer is what the window server composites. Its geometry and visibility say whether a
// presented surface can appear at all, independently of the resolve.
static id layerValue(id layer,NSString *key) {
 return [layer respondsToSelector:NSSelectorFromString(key)]?[layer valueForKey:key]:@"?";
}
// The layer's contents after a present is the surface the compositor samples; the class and
// IOSurface ID say whether it is the drawable this command buffer just presented. A private
// CAIOSurface is identified by CoreFoundation's type name and its own description.
static id layerContentsValue(id layer) {
 return [layer respondsToSelector:NSSelectorFromString(@"contents")]?[layer valueForKey:@"contents"]:nil;
}
static NSString *layerContents(id layer) {
 id contents=layerContentsValue(layer);
 if(!contents)return @"none";
 const CFTypeRef ref=(__bridge CFTypeRef)contents;
 const CFTypeID type=CFGetTypeID(ref);
 if(type==IOSurfaceGetTypeID())
  return [NSString stringWithFormat:@"IOSurface %u",IOSurfaceGetID((__bridge IOSurfaceRef)contents)];
 CFStringRef typeName=CFCopyTypeIDDescription(type),description=CFCopyDescription(ref);
 NSString *text=[NSString stringWithFormat:@"%@(%lu) %@",
   typeName?(__bridge NSString *)typeName:@"?",(unsigned long)type,
   description?(__bridge NSString *)description:@"?"];
 if(typeName)CFRelease(typeName);
 if(description)CFRelease(description);
 text=[text stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
 return text.length>300?[text substringToIndex:300]:text;
}
// QuartzCore's CAImageQueue is private; resolve its accessors at runtime. The queue's own size and
// the surface it says is displayed are what the window server should sample, independently of the
// layer geometry: a 375x812 queue in a 1125x2436 layer is the 1/3-scale frame, and a displayed
// surface that is not the drawable we presented is a lost handoff.
static bool isImageQueue(id contents) {
 if(!contents)return false;
 CFStringRef name=CFCopyTypeIDDescription(CFGetTypeID((__bridge CFTypeRef)contents));
 const bool yes=name && CFStringCompare(name,CFSTR("CAImageQueue"),0)==kCFCompareEqualTo;
 if(name)CFRelease(name);
 return yes;
}
static void logImageQueue(id contents,const char *when) {
 if(!isImageQueue(contents))return;
 static std::once_flag once;
 static size_t (*width)(id),(*height)(id),(*rowBytes)(id);
 static uint32_t (*pixelFormat)(id);
 static IOSurfaceRef (*displayed)(id);
 static uint64_t (*unconsumed)(id);
 std::call_once(once,[]{
  width=(size_t(*)(id))dlsym(RTLD_DEFAULT,"CAImageQueueGetWidth");
  height=(size_t(*)(id))dlsym(RTLD_DEFAULT,"CAImageQueueGetHeight");
  rowBytes=(size_t(*)(id))dlsym(RTLD_DEFAULT,"CAImageQueueGetBytesPerRow");
  pixelFormat=(uint32_t(*)(id))dlsym(RTLD_DEFAULT,"CAImageQueueGetPixelFormat");
  displayed=(IOSurfaceRef(*)(id))dlsym(RTLD_DEFAULT,"CAImageQueueGetDisplayedSurface");
  unconsumed=(uint64_t(*)(id))dlsym(RTLD_DEFAULT,"CAImageQueueGetUnconsumedCount");
 });
 if(!width || !height)return;
 IOSurfaceRef surface=displayed?(IOSurfaceRef)displayed(contents):NULL;
 double mean[3]={-1,-1,-1};
 if(surface)surfaceMean(surface,mean);
 NBLOG(@"native-metal: image queue %s %zux%zu row %zu format %u displayed %u mean %.1f %.1f %.1f unconsumed %llu",
       when,width(contents),height(contents),rowBytes?rowBytes(contents):0,pixelFormat?pixelFormat(contents):0,
       surface?IOSurfaceGetID(surface):0,mean[0],mean[1],mean[2],unconsumed?unconsumed(contents):0);
}
// A layer's background colour is what shows where the layer has no contents: a grey map view
// background behind an empty MetalLayer is the grey screen.
static NSString *layerColor(id layer) {
 id color=[layer respondsToSelector:NSSelectorFromString(@"backgroundColor")]?[layer valueForKey:@"backgroundColor"]:nil;
 if(!color)return @"none";
 return [NSString stringWithFormat:@"%@",color];   // a CGColor's description lists its components
}
static void logDrawableLayer(id drawable) {
 id layer=[drawable valueForKey:@"layer"];   // CAMetalDrawable's layer, not in the MTLDrawable protocol
 if(!layer)return;
 id superlayer=[layer valueForKey:@"superlayer"];
 NBLOG(@"native-metal: drawable layer %@ bounds %@ position %@ hidden %@ opacity %@ superlayer %@ presentsWithTransaction %@ displaySyncEnabled %@ maximumDrawableCount %@ drawableSize %@ pixelFormat %@ framebufferOnly %@ opaque %@ contents %@ bg %@",
       NSStringFromClass([layer class]),layerValue(layer,@"bounds"),layerValue(layer,@"position"),
       layerValue(layer,@"hidden"),layerValue(layer,@"opacity"),
       superlayer?NSStringFromClass([superlayer class]):@"none",
       layerValue(layer,@"presentsWithTransaction"),layerValue(layer,@"displaySyncEnabled"),
       layerValue(layer,@"maximumDrawableCount"),layerValue(layer,@"drawableSize"),
       layerValue(layer,@"pixelFormat"),layerValue(layer,@"framebufferOnly"),layerValue(layer,@"opaque"),
       layerContents(layer),layerColor(layer));
 // The geometry the compositor uses to place the layer: a contentsScale of 1 (or a contentsRect of
 // 1/3) shrinks or crops a full-size drawable independently of the surface the app presented.
 NBLOG(@"native-metal: drawable geometry frame %@ anchor %@ contentsScale %@ contentsRect %@ contentsGravity %@ transform %@ masksToBounds %@",
       layerValue(layer,@"frame"),layerValue(layer,@"anchorPoint"),layerValue(layer,@"contentsScale"),
       layerValue(layer,@"contentsRect"),layerValue(layer,@"contentsGravity"),
       layerValue(layer,@"transform"),layerValue(layer,@"masksToBounds"));
 logImageQueue(layerContentsValue(layer),"drawable layer");
}
// Walk from the drawable's MetalLayer up to the window: a hidden or masked superlayer, or a
// sibling drawn over it, hides a surface that presented correctly.
static void logLayerChain(id drawable) {
 id layer=[drawable valueForKey:@"layer"];
 for(unsigned depth=0;depth<8 && layer;depth++) {
  NBLOG(@"native-metal: layer chain %u %@ frame %@ contentsScale %@ bounds %@ position %@ hidden %@ opacity %@ opaque %@ masksToBounds %@ bg %@ contents %@",
        depth,NSStringFromClass([layer class]),layerValue(layer,@"frame"),layerValue(layer,@"contentsScale"),
        layerValue(layer,@"bounds"),layerValue(layer,@"position"),
        layerValue(layer,@"hidden"),layerValue(layer,@"opacity"),layerValue(layer,@"opaque"),
        layerValue(layer,@"masksToBounds"),layerColor(layer),layerContents(layer));
  id mask=[layer valueForKey:@"mask"];
  if(mask) NBLOG(@"native-metal: layer mask %u %@ bounds %@",depth,NSStringFromClass([mask class]),layerValue(mask,@"bounds"));
  // Siblings drawn after the MetalLayer hide it even when its own surface is correct. Log them
  // at every depth: the cover can be a sibling of any ancestor, not only of the MetalLayer.
  id superlayer=[layer valueForKey:@"superlayer"];
  NSArray *sublayers=[superlayer valueForKey:@"sublayers"];
  if([sublayers isKindOfClass:[NSArray class]]) {
   const NSUInteger index=[sublayers indexOfObjectIdenticalTo:layer];
   NBLOG(@"native-metal: layer siblings depth %u superlayer %@ index %lu count %lu",depth,
         NSStringFromClass([superlayer class]),(unsigned long)index,(unsigned long)sublayers.count);
   for(NSUInteger i=0;i<sublayers.count && i<12;i++) {
    id sibling=sublayers[i];
    NBLOG(@"native-metal: layer sibling depth %u %lu %@ frame %@ bounds %@ position %@ z %@ hidden %@ opacity %@ masks %@ bg %@ contents %@",
          depth,(unsigned long)i,NSStringFromClass([sibling class]),layerValue(sibling,@"frame"),
          layerValue(sibling,@"bounds"),layerValue(sibling,@"position"),layerValue(sibling,@"zPosition"),
          layerValue(sibling,@"hidden"),layerValue(sibling,@"opacity"),layerValue(sibling,@"masksToBounds"),
          layerColor(sibling),layerContents(sibling));
   }
  }
  layer=superlayer;
 }
}
static void logAppWindows(void) {
 Class appClass=NSClassFromString(@"UIApplication");
 if(!appClass)return;
 id app=((id(*)(id,SEL))objc_msgSend)(appClass,NSSelectorFromString(@"sharedApplication"));
 if(!app)return;
 id keyWindow=((id(*)(id,SEL))objc_msgSend)(app,NSSelectorFromString(@"keyWindow"));
 NBLOG(@"native-metal: app keyWindow %@",keyWindow?NSStringFromClass([keyWindow class]):@"none");
 NSArray *windows=[app valueForKey:@"windows"];
 if(![windows isKindOfClass:[NSArray class]])return;
 NBLOG(@"native-metal: app windows count %lu",(unsigned long)windows.count);
 for(NSUInteger i=0;i<windows.count && i<8;i++) {
  id window=windows[i];
  id rootVC=((id(*)(id,SEL))objc_msgSend)(window,NSSelectorFromString(@"rootViewController"));
  id layer=[window valueForKey:@"layer"];
  NBLOG(@"native-metal: app window %lu %@ frame %@ bounds %@ hidden %@ alpha %@ level %@ rootVC %@ layer %@ frame %@ bounds %@ hidden %@ opacity %@ masks %@ bg %@ contents %@ sublayers %lu",
        (unsigned long)i,NSStringFromClass([window class]),[window valueForKey:@"frame"],[window valueForKey:@"bounds"],
        [window valueForKey:@"hidden"],[window valueForKey:@"alpha"],[window valueForKey:@"windowLevel"],
        rootVC?NSStringFromClass([rootVC class]):@"none",layer?NSStringFromClass([layer class]):@"none",
        layerValue(layer,@"frame"),layerValue(layer,@"bounds"),layerValue(layer,@"hidden"),
        layerValue(layer,@"opacity"),layerValue(layer,@"masksToBounds"),layerColor(layer),layerContents(layer),
        (unsigned long)[[layer valueForKey:@"sublayers"] count]);
 }
}
// The map's MetalLayer sits in a VKMapView whose own contents is a full-screen CABackingStore.
// When the compositor shows that backing store instead of the drawable, its buffer is the black
// frame. SWEETMTL_INTROSPECT=1 dumps the private accessors once, and the IOSurface behind them.
static void logBackingStore(id drawable) {
 const char *value=getenv("SWEETMTL_INTROSPECT");
 if(!value || !*value || *value=='0')return;
 id layer=[drawable valueForKey:@"layer"];
 id superlayer=[layer valueForKey:@"superlayer"];
 id contents=layerContentsValue(superlayer);
 if(!contents)return;
 static std::once_flag once;
 std::call_once(once,[contents]{
  NBLOG(@"native-metal: superlayer contents class %@ desc %@",NSStringFromClass([contents class]),contents);
  for(NSString *key in @[@"buffer",@"iosurface",@"surface",@"imageQueue",@"width",@"height"]) {
   SEL sel=NSSelectorFromString(key);
   if(![contents respondsToSelector:sel])continue;
   @try {
    id value=((id(*)(id,SEL))objc_msgSend)(contents,sel);
    NBLOG(@"native-metal: superlayer contents -%@ -> %@ %@",key,value?NSStringFromClass([value class]):@"nil",value?value:@"nil");
    if(value && CFGetTypeID((__bridge CFTypeRef)value)==IOSurfaceGetTypeID()) {
     double mean[3];
     if(surfaceMean((__bridge IOSurfaceRef)value,mean))
      NBLOG(@"native-metal: superlayer surface %u mean %.1f %.1f %.1f",IOSurfaceGetID((__bridge IOSurfaceRef)value),mean[0],mean[1],mean[2]);
    }
   } @catch(id error) {
    NBLOG(@"native-metal: superlayer contents -%@ raised %@",key,error);
   }
  }
 });
}
// _MKMapLayerHostingLayer is the last local layer above the map view. If it is a CALayerHost,
// its contextId names the render server context whose root layer the compositor actually draws;
// that root can stay at the 44 pt launch height even when the host layer is 375x812. Log the
// class chain and the context root, and with SWEETMTL_CONTEXTFIX=1 resize a 44 pt root to the
// host bounds. The app-side snap walks only the local superlayer chain, so it never sees this.
static void logHostingContextLayer(id layer,unsigned depth) {
 if(!layer || depth>10)return;
 NSArray *sublayers=[layer valueForKey:@"sublayers"];
 NBLOG(@"native-metal: hosting context layer %u %@ bounds %@ frame %@ position %@ contentsScale %@ masks %@ hidden %@ opacity %@ bg %@ opaque %@ contents %@ sublayers %lu",
       depth,NSStringFromClass([layer class]),layerValue(layer,@"bounds"),layerValue(layer,@"frame"),
       layerValue(layer,@"position"),layerValue(layer,@"contentsScale"),layerValue(layer,@"masksToBounds"),
       layerValue(layer,@"hidden"),layerValue(layer,@"opacity"),layerValue(layer,@"backgroundColor"),
       layerValue(layer,@"opaque"),layerContents(layer),
       (unsigned long)([sublayers isKindOfClass:[NSArray class]]?sublayers.count:0));
 if(![sublayers isKindOfClass:[NSArray class]])return;
 for(NSUInteger i=0;i<sublayers.count && i<8;i++)logHostingContextLayer(sublayers[i],depth+1);
}
// The context root can be full-screen while the map layer inside it is still the 44 pt launch
// rect. The app-side snap only walks the app's own superlayer chain, so it never reaches that
// remote layer. Walk the context tree and, with SWEETMTL_CONTEXTFIX=2, resize small map-like
// layers to the host bounds.
static void fixHostingContextLayer(id layer,unsigned depth,CGRect hostBounds) {
 if(!layer || depth>10)return;
 NSArray *sublayers=[layer valueForKey:@"sublayers"];
 NSValue *boundsValue=[layer valueForKey:@"bounds"];
 CGRect bounds={{0,0},{0,0}};
 const bool hasBounds=[boundsValue isKindOfClass:[NSValue class]];
 if(hasBounds)[boundsValue getValue:&bounds];
 id contents=[layer valueForKey:@"contents"];
 NSString *contentsName=contents?NSStringFromClass([contents class]):@"";
 NSString *className=NSStringFromClass([layer class]);
 const bool mapLike=[contentsName rangeOfString:@"ImageQueue"].location!=NSNotFound ||
                    [className rangeOfString:@"Metal"].location!=NSNotFound;
 const bool statusBar=[className rangeOfString:@"StatusBar"].location!=NSNotFound;
 if(hasBounds && bounds.size.width>100 && bounds.size.height>0 && bounds.size.height<100) {
  if(mapLike && !statusBar) {
   Class transaction=NSClassFromString(@"CATransaction");
   if(transaction) {
    ((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"begin"));
    ((void(*)(id,SEL,BOOL))objc_msgSend)(transaction,NSSelectorFromString(@"setDisableActions:"),YES);
   }
   ((void(*)(id,SEL,CGRect))objc_msgSend)(layer,NSSelectorFromString(@"setBounds:"),hostBounds);
   const CGPoint center={hostBounds.size.width/2,hostBounds.size.height/2};
   ((void(*)(id,SEL,CGPoint))objc_msgSend)(layer,NSSelectorFromString(@"setPosition:"),center);
   if(transaction)((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"commit"));
   NBLOG(@"native-metal: context fix depth %u %@ bounds {{%g, %g}, {%g, %g}} -> {{%g, %g}, {%g, %g}} contents %@",
         depth,className,bounds.origin.x,bounds.origin.y,bounds.size.width,bounds.size.height,
         hostBounds.origin.x,hostBounds.origin.y,hostBounds.size.width,hostBounds.size.height,contentsName);
  } else {
   NBLOG(@"native-metal: context small depth %u %@ bounds {{%g, %g}, {%g, %g}} masks %@ bg %@ contents %@",
         depth,className,bounds.origin.x,bounds.origin.y,bounds.size.width,bounds.size.height,
         layerValue(layer,@"masksToBounds"),layerValue(layer,@"backgroundColor"),contentsName);
  }
 }
 if([sublayers isKindOfClass:[NSArray class]]) {
  for(NSUInteger i=0;i<sublayers.count && i<16;i++)fixHostingContextLayer(sublayers[i],depth+1,hostBounds);
 }
}
static void fixHostingContext(id drawable) {
 const char *value=getenv("SWEETMTL_CONTEXTFIX");
 if(!value || strcmp(value,"2")!=0)return;
 id layer=[drawable valueForKey:@"layer"];
 for(unsigned depth=0;depth<8 && layer;depth++) {
  NSString *name=NSStringFromClass([layer class]);
  if([name rangeOfString:@"Hosting"].location==NSNotFound) {
   layer=[layer valueForKey:@"superlayer"];
   continue;
  }
  if(![layer respondsToSelector:NSSelectorFromString(@"context")])return;
  id context=[layer valueForKey:@"context"];
  if(!context)return;
  id root=nil;
  const char *rootKeys[]={"layer","_layer","rootLayer","_rootLayer","hostLayer","root"};
  for(unsigned i=0;i<sizeof(rootKeys)/sizeof(rootKeys[0]);i++) {
   NSString *key=[NSString stringWithUTF8String:rootKeys[i]];
   if(![context respondsToSelector:NSSelectorFromString(key)])continue;
   id candidate=[context valueForKey:key];
   if(!candidate)continue;
   NSValue *candidateBoundsValue=[candidate respondsToSelector:NSSelectorFromString(@"bounds")]?[candidate valueForKey:@"bounds"]:nil;
   if(!root)root=candidate;
   if([candidateBoundsValue isKindOfClass:[NSValue class]]) {
    CGRect candidateBounds;[candidateBoundsValue getValue:&candidateBounds];
    if(candidateBounds.size.height>0 && candidateBounds.size.height<100)root=candidate;
   }
  }
  if(!root)return;
  NSValue *hostBoundsValue=[layer valueForKey:@"bounds"];
  if(![hostBoundsValue isKindOfClass:[NSValue class]])return;
  CGRect hostBounds;[hostBoundsValue getValue:&hostBounds];
  fixHostingContextLayer(root,0,hostBounds);
  return;
 }
}
// The hosting layer is a private MapKit class, so the property that names the remote context is not
// documented. Log the class's own ivars and the methods whose names mention the context or geometry;
// this is read-only and tells the next build where to look if the context has no root layer.
static void logHostingLayerInternals(id layer) {
 unsigned count=0;
 Ivar *ivars=class_copyIvarList([layer class],&count);
 NBLOG(@"native-metal: hosting ivars %u",count);
 for(unsigned i=0;i<count && i<40;i++) {
  const char *name=ivar_getName(ivars[i]);
  const char *type=ivar_getTypeEncoding(ivars[i]);
  if(!name)continue;
  const char kind=type?type[0]:'?';
  if(kind=='@'||kind=='c'||kind=='i'||kind=='I'||kind=='s'||kind=='S'||kind=='l'||kind=='L'||
     kind=='q'||kind=='Q'||kind=='B'||kind=='f'||kind=='d') {
   id value=nil;
   @try { value=[layer valueForKey:[NSString stringWithUTF8String:name]]; } @catch(id error) { value=nil; }
   NBLOG(@"native-metal: hosting ivar %s type %s value %@",name,type?type:"?",value?value:@"nil");
  } else {
   NBLOG(@"native-metal: hosting ivar %s type %s value <not read>",name,type?type:"?");
  }
 }
 free(ivars);
 count=0;
 Method *methods=class_copyMethodList([layer class],&count);
 NBLOG(@"native-metal: hosting methods %u",count);
 for(unsigned i=0;i<count && i<80;i++) {
  const char *name=sel_getName(method_getName(methods[i]));
  if(!name)continue;
  if(strstr(name,"context")||strstr(name,"host")||strstr(name,"layer")||strstr(name,"bounds")||
     strstr(name,"frame")||strstr(name,"size")||strstr(name,"geometry"))
   NBLOG(@"native-metal: hosting method %s",name);
 }
 free(methods);
}
static void logHostingContext(id drawable) {
 const char *value=getenv("SWEETMTL_INTROSPECT");
 if(!value || !*value || *value=='0')return;
 id layer=[drawable valueForKey:@"layer"];
 for(unsigned depth=0;depth<8 && layer;depth++) {
  NSString *name=NSStringFromClass([layer class]);
  if([name rangeOfString:@"Hosting"].location!=NSNotFound ||
     [layer respondsToSelector:NSSelectorFromString(@"contextId")]) {
   static std::once_flag once;
   std::call_once(once,[layer,name,depth]{
    const bool hasContextId=[layer respondsToSelector:NSSelectorFromString(@"contextId")];
    const bool hasContext=[layer respondsToSelector:NSSelectorFromString(@"context")];
    id contextObject=hasContext?[layer valueForKey:@"context"]:nil;
    NBLOG(@"native-metal: hosting layer %@ at depth %u contextId %@ context %@",name,depth,
          hasContextId?layerValue(layer,@"contextId"):@"?",
          hasContext?contextObject:@"?");
    for(Class cls=[layer class];cls;cls=class_getSuperclass(cls))
     NBLOG(@"native-metal: hosting class %@",NSStringFromClass(cls));
    logHostingLayerInternals(layer);
    if(!hasContextId && !contextObject)return;
    @try {
     id context=contextObject;
     if(!context && hasContextId) {
      const unsigned int contextId=[[layer valueForKey:@"contextId"] unsignedIntValue];
      if(!contextId)return;
      Class contextClass=NSClassFromString(@"CAContext");
      if(!contextClass || ![contextClass respondsToSelector:NSSelectorFromString(@"contextWithId:")])return;
      context=((id(*)(id,SEL,unsigned int))objc_msgSend)(contextClass,NSSelectorFromString(@"contextWithId:"),contextId);
      NBLOG(@"native-metal: hosting context id %u object %@",contextId,context?NSStringFromClass([context class]):@"nil");
     }
     if(!context)return;
     NBLOG(@"native-metal: hosting context %@ id %@ slot %@ valid %@ description %@",
           NSStringFromClass([context class]),layerValue(context,@"contextId"),layerValue(context,@"slotId"),
           layerValue(context,@"valid"),context);
     id root=nil;
     const char *rootKeys[]={"layer","_layer","rootLayer","_rootLayer","hostLayer","root"};
     for(unsigned i=0;i<sizeof(rootKeys)/sizeof(rootKeys[0]);i++) {
      NSString *key=[NSString stringWithUTF8String:rootKeys[i]];
      if(![context respondsToSelector:NSSelectorFromString(key)])continue;
      id candidate=[context valueForKey:key];
      if(!candidate)continue;
      NSValue *boundsValue=[candidate respondsToSelector:NSSelectorFromString(@"bounds")]?[candidate valueForKey:@"bounds"]:nil;
      // CGRectZero is not visible through this file's includes; use a literal zero rect.
      CGRect bounds={{0,0},{0,0}};
      const bool hasBounds=[boundsValue isKindOfClass:[NSValue class]];
      if(hasBounds)[boundsValue getValue:&bounds];
      NBLOG(@"native-metal: hosting context candidate %s %@ bounds {{%g, %g}, {%g, %g}} same-as-host %d",
            rootKeys[i],NSStringFromClass([candidate class]),bounds.origin.x,bounds.origin.y,bounds.size.width,bounds.size.height,candidate==layer);
      if(!root)root=candidate;
      if(hasBounds && bounds.size.height>0 && bounds.size.height<100)root=candidate;
     }
     NBLOG(@"native-metal: hosting context root %@ same-as-host %d",root?NSStringFromClass([root class]):@"nil",root==layer);
     if(!root)return;
     logHostingContextLayer(root,0);
     const char *fix=getenv("SWEETMTL_CONTEXTFIX");
     if(!fix || !*fix || *fix=='0')return;
     NSValue *rootBoundsValue=[root valueForKey:@"bounds"];
     NSValue *hostBoundsValue=[layer valueForKey:@"bounds"];
     if(![rootBoundsValue isKindOfClass:[NSValue class]] || ![hostBoundsValue isKindOfClass:[NSValue class]])return;
     CGRect rootBounds,hostBounds;[rootBoundsValue getValue:&rootBounds];[hostBoundsValue getValue:&hostBounds];
     NBLOG(@"native-metal: hosting context bounds {{%g, %g}, {%g, %g}} host {{%g, %g}, {%g, %g}}",
           rootBounds.origin.x,rootBounds.origin.y,rootBounds.size.width,rootBounds.size.height,
           hostBounds.origin.x,hostBounds.origin.y,hostBounds.size.width,hostBounds.size.height);
     if(rootBounds.size.height<=0 || rootBounds.size.height>=100 || hostBounds.size.height<=100)return;
     Class transaction=NSClassFromString(@"CATransaction");
     if(transaction) {
      ((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"begin"));
      ((void(*)(id,SEL,BOOL))objc_msgSend)(transaction,NSSelectorFromString(@"setDisableActions:"),YES);
     }
     ((void(*)(id,SEL,CGRect))objc_msgSend)(root,NSSelectorFromString(@"setBounds:"),hostBounds);
     const CGPoint center={hostBounds.size.width/2,hostBounds.size.height/2};
     ((void(*)(id,SEL,CGPoint))objc_msgSend)(root,NSSelectorFromString(@"setPosition:"),center);
     if(transaction)((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"commit"));
     NBLOG(@"native-metal: hosting context resized to {{%g, %g}, {%g, %g}} position %g,%g",
           hostBounds.origin.x,hostBounds.origin.y,hostBounds.size.width,hostBounds.size.height,center.x,center.y);
    } @catch(id error) {
     NBLOG(@"native-metal: hosting context raised %@",error);
    }
   });
   return;
  }
  layer=[layer valueForKey:@"superlayer"];
 }
}
// The model layer can be full-screen while the render server still draws an older geometry: an
// implicit bounds animation that never advances (a compositor animation clock that does not tick)
// leaves the presentation layer at its start value. SWEETMTL_LAYERS=1 logs the presentation layer
// and the animation keys; SWEETMTL_KILLANIM=1 removes the animations on the drawable's layer chain
// for the first 300 presents, snapping the render server to the model values.
static void logLayerPresentation(id drawable) {
 const char *value=getenv("SWEETMTL_LAYERS");
 if(!value || !*value || *value=='0')return;
 id layer=[drawable valueForKey:@"layer"];
 id lastWindow=nil;
 for(unsigned depth=0;depth<6 && layer;depth++) {
  // CALayer has no window property; the layer's delegate is usually the UIView that owns it.
  id delegate=[layer valueForKey:@"delegate"];
  id window=[delegate respondsToSelector:NSSelectorFromString(@"window")]?[delegate valueForKey:@"window"]:nil;
  if(window && window!=lastWindow) {
   NBLOG(@"native-metal: layer window %u %@ frame %@ bounds %@",depth,NSStringFromClass([window class]),layerValue(window,@"frame"),layerValue(window,@"bounds"));
   lastWindow=window;
  }
  id presentation=[layer respondsToSelector:NSSelectorFromString(@"presentationLayer")]?[layer valueForKey:@"presentationLayer"]:nil;
  NSArray *keys=[layer respondsToSelector:NSSelectorFromString(@"animationKeys")]?[layer valueForKey:@"animationKeys"]:nil;
  NBLOG(@"native-metal: layer presentation %u %@ model bounds %@ position %@ presentation bounds %@ position %@ animations %@",
        depth,NSStringFromClass([layer class]),layerValue(layer,@"bounds"),layerValue(layer,@"position"),
        presentation?layerValue(presentation,@"bounds"):@"nil",presentation?layerValue(presentation,@"position"):@"nil",
        keys.count?keys:@"none");
  layer=[layer valueForKey:@"superlayer"];
 }
}
static void killLayerAnimations(id drawable) {
 const char *value=getenv("SWEETMTL_KILLANIM");
 if(!value || !*value || *value=='0')return;
 id layer=[drawable valueForKey:@"layer"];
 for(unsigned depth=0;depth<8 && layer;depth++) {
  NSArray *keys=[layer respondsToSelector:NSSelectorFromString(@"animationKeys")]?[layer valueForKey:@"animationKeys"]:nil;
  if(keys.count)
   NBLOG(@"native-metal: removing %lu animation(s) %@ from %@ at depth %u",(unsigned long)keys.count,keys,NSStringFromClass([layer class]),depth);
  // Call it even when the app sees no keys: the render server can hold an animation that the
  // app's copy has already dropped, and the removal is what makes it fall back to the model.
  ((void(*)(id,SEL))objc_msgSend)(layer,NSSelectorFromString(@"removeAllAnimations"));
  layer=[layer valueForKey:@"superlayer"];
 }
}
// SWEETMTL_KILLGEOM=1 removes only the geometry animations (bounds/position/frame/transform)
// from the drawable's layer chain. The launch layout animation freezes in the render server at
// its 44 pt start value even when the app's layer tree reports no animation keys, and the removal
// is what drops the render server's copy back to the model bounds. Unlike SWEETMTL_KILLANIM,
// this leaves the map's contents animations alone, so the live view keeps updating.
static void killGeometryAnimations(id drawable) {
 const char *value=getenv("SWEETMTL_KILLGEOM");
 if(!value || !*value || *value=='0')return;
 static const char *keys[]={"bounds","position","frame","transform"};
 id layer=[drawable valueForKey:@"layer"];
 for(unsigned depth=0;depth<8 && layer;depth++) {
  SEL remove=NSSelectorFromString(@"removeAnimationForKey:");
  if([layer respondsToSelector:remove]) {
   for(unsigned i=0;i<sizeof(keys)/sizeof(keys[0]);i++)
    ((void(*)(id,SEL,id))objc_msgSend)(layer,remove,[NSString stringWithUTF8String:keys[i]]);
  }
  layer=[layer valueForKey:@"superlayer"];
 }
}
// SWEETMTL_SNAPEVERY=<n> repeats the two-phase geometry nudge every n presents, so a render
// server that falls back to the 44 pt launch frame (for example when the location alert
// appears) is pushed to the app's 375x812 bounds again. 0 keeps the one-shot launch snap.
static int snapEveryPresents(void) {
 static int every=-1;
 if(every<0) {
  const char *value=getenv("SWEETMTL_SNAPEVERY");
  every=value?atoi(value):0;
  if(every<0)every=0;
 }
 return every;
}
// The render server can keep the map layer at the launch frame's bounds (44 pt, the status bar)
// while the app's model and presentation layers are 375x812. Setting a different value and then
// restoring it in one transaction is coalesced to a no-op, so the change has to span two presents:
// the first commit carries 367x804, the second carries the saved 375x812. The first version read
// each superlayer's bounds for the restore, which phase 0 had already shrunk, so layers 0 and 1
// stayed at 374x811; save the layer's own geometry instead.
static CGRect gSnapBounds[8];
static CGPoint gSnapPositions[8];
static bool gSnapSaved[8];
static void snapLayerGeometry(id drawable,uint64_t presentCount) {
 const char *value=getenv("SWEETMTL_SNAP");
 if(!value || !*value || *value=='0')return;
 if(presentCount>1)return;
 const bool restore=presentCount==1;
 id layer=[drawable valueForKey:@"layer"];
 Class transaction=NSClassFromString(@"CATransaction");
 if(transaction) {
  ((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"begin"));
  ((void(*)(id,SEL,BOOL))objc_msgSend)(transaction,NSSelectorFromString(@"setDisableActions:"),YES);
 }
 // Walk the whole superlayer chain, not just the drawable, VKMapView and the hosting
 // layer. Layers 3 and 4 have masksToBounds=1; if the render server kept their launch
 // bounds (44 pt), they clip the map even when layers 0-2 are full-screen.
 for(unsigned depth=0;depth<8 && layer;depth++) {
  NSValue *boundsValue=[layer valueForKey:@"bounds"];
  NSValue *positionValue=[layer valueForKey:@"position"];
  if(![boundsValue isKindOfClass:[NSValue class]] || ![positionValue isKindOfClass:[NSValue class]])break;
  CGRect bounds={{0,0},{0,0}};[boundsValue getValue:&bounds];
  CGPoint position={0,0};[positionValue getValue:&position];
  if(bounds.size.width<1 || bounds.size.height<1)break;
  CGRect target=bounds;
  CGPoint targetPosition=position;
  if(!restore) {
   gSnapBounds[depth]=bounds;
   gSnapPositions[depth]=position;
   gSnapSaved[depth]=true;
   target.size.width-=8;
   target.size.height-=8;
   targetPosition.x+=4;
   targetPosition.y+=4;
  } else if(gSnapSaved[depth]) {
   target=gSnapBounds[depth];
   targetPosition=gSnapPositions[depth];
  }
  NSString *targetBoundsText=[NSString stringWithFormat:@"{{%g, %g}, {%g, %g}}",target.origin.x,target.origin.y,target.size.width,target.size.height];
  NSString *targetPositionText=[NSString stringWithFormat:@"{%g, %g}",targetPosition.x,targetPosition.y];
  NBLOG(@"native-metal: snap phase %llu %u %@ bounds %@ -> %@ position %@ -> %@",(unsigned long long)presentCount,depth,NSStringFromClass([layer class]),
        layerValue(layer,@"bounds"),targetBoundsText,layerValue(layer,@"position"),targetPositionText);
  ((void(*)(id,SEL,CGRect))objc_msgSend)(layer,NSSelectorFromString(@"setBounds:"),target);
  ((void(*)(id,SEL,CGPoint))objc_msgSend)(layer,NSSelectorFromString(@"setPosition:"),targetPosition);
  layer=[layer valueForKey:@"superlayer"];
 }
 if(transaction) ((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"commit"));
 // A nested transaction only merges into the app's open transaction; flush sends it to the
 // render server even when the app's runloop is in the middle of a render pass.
 if(transaction) ((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"flush"));
}
// The snap above runs on the completion thread. The map view's own layout, which is what gives a
// remote context its size, runs on the main thread; a bounds change made here may never reach it.
// SWEETMTL_MAINSNAP=1 repeats the two-phase nudge on the main queue and asks the owning view to
// lay out, so the map context is rebuilt at the window's 375x812 instead of the launch 44 pt.
static void mainThreadSnap(id drawable,uint64_t presentCount) {
 const char *value=getenv("SWEETMTL_MAINSNAP");
 if(!value || !*value || *value=='0')return;
 if(presentCount>1)return;
 static std::atomic<bool> scheduled;
 if(scheduled.exchange(true))return;
 id layer=[drawable valueForKey:@"layer"];
 id mapView=[layer valueForKey:@"superlayer"];
 if(!mapView)return;
 NSValue *boundsValue=[mapView valueForKey:@"bounds"];
 NSValue *positionValue=[mapView valueForKey:@"position"];
 if(![boundsValue isKindOfClass:[NSValue class]] || ![positionValue isKindOfClass:[NSValue class]])return;
 CGRect bounds;[boundsValue getValue:&bounds];
 CGPoint position;[positionValue getValue:&position];
 if(bounds.size.width<1 || bounds.size.height<1)return;
 id delegate=[mapView valueForKey:@"delegate"];
 for(int phase=0;phase<2;phase++) {
  void (^block)(void)=^{
   Class transaction=NSClassFromString(@"CATransaction");
   if(transaction) {
    ((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"begin"));
    ((void(*)(id,SEL,BOOL))objc_msgSend)(transaction,NSSelectorFromString(@"setDisableActions:"),YES);
   }
   CGRect target=bounds;CGPoint targetPosition=position;
   if(phase==0){target.size.width-=8;target.size.height-=8;targetPosition.x+=4;targetPosition.y+=4;}
   ((void(*)(id,SEL,CGRect))objc_msgSend)(mapView,NSSelectorFromString(@"setBounds:"),target);
   ((void(*)(id,SEL,CGPoint))objc_msgSend)(mapView,NSSelectorFromString(@"setPosition:"),targetPosition);
   id targets[2]={mapView,delegate};
   for(unsigned i=0;i<2;i++) {
    id targetView=targets[i];
    if(!targetView)continue;
    if([targetView respondsToSelector:NSSelectorFromString(@"setNeedsLayout")])
     ((void(*)(id,SEL))objc_msgSend)(targetView,NSSelectorFromString(@"setNeedsLayout"));
    if([targetView respondsToSelector:NSSelectorFromString(@"layoutIfNeeded")])
     ((void(*)(id,SEL))objc_msgSend)(targetView,NSSelectorFromString(@"layoutIfNeeded"));
   }
   if(transaction)((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"commit"));
   NBLOG(@"native-metal: main snap phase %d %@ bounds {{%g, %g}, {%g, %g}} position %g,%g",phase,
         NSStringFromClass([mapView class]),target.origin.x,target.origin.y,target.size.width,target.size.height,
         targetPosition.x,targetPosition.y);
  };
  // A render-server commit has to land between the two phases; the main queue may otherwise run
  // both blocks in one turn, which Core Animation coalesces back to the value it already has.
  if(phase==0)dispatch_async(dispatch_get_main_queue(),block);
  else dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(100*NSEC_PER_MSEC)),dispatch_get_main_queue(),block);
 }
}
// The map's MetalLayer sits in a VKMapView with a near-black background and a full-screen
// CABackingStore. SWEETMTL_CLEARBG=1 clears the background (2 also drops the contents) so the
// drawable is not hidden behind its own superlayer; SWEETMTL_Z=1 lifts the map layer instead.
static void clearMapBackdrop(id drawable) {
 const char *value=getenv("SWEETMTL_CLEARBG");
 if(!value || !*value || *value=='0')return;
 id layer=[drawable valueForKey:@"layer"];
 id superlayer=[layer valueForKey:@"superlayer"];
 if(!superlayer)return;
 Class colorClass=NSClassFromString(@"UIColor");
 id clearColor=colorClass?((id(*)(id,SEL))objc_msgSend)(colorClass,NSSelectorFromString(@"clearColor")):nil;
 id clearCGColor=clearColor?((id(*)(id,SEL))objc_msgSend)(clearColor,NSSelectorFromString(@"CGColor")):nil;
 if(clearCGColor) ((void(*)(id,SEL,id))objc_msgSend)(superlayer,NSSelectorFromString(@"setBackgroundColor:"),clearCGColor);
 if(value[0]>='2') ((void(*)(id,SEL,id))objc_msgSend)(superlayer,NSSelectorFromString(@"setContents:"),nil);
 static std::atomic<uint64_t> logs;
 if(logs++<4) NBLOG(@"native-metal: cleared map backdrop %@ mode %s",NSStringFromClass([superlayer class]),value);
}
// The Maps bottom sheet is a sibling above the map view. On this stack the sheet container's
// backing store comes out opaque black from y=44 down, which covers the live map below the
// status bar. SWEETMTL_SHEETFIX=1 clears the sibling's background/contents/opaque, 2 hides it;
// the log names the sibling so a cover can be told from a clipped map.
//
// The cover is committed by the sheet's presentation, which lands after the map's last Metal
// present (the sheet occludes the map and VectorKit stops presenting), so a fix driven only by
// presents runs too early. SWEETMTL_SHEETFIX=7 keeps a 250 ms timer on the captured map layer:
// the first 12 s hide the matched sibling (does the map fill the screen?), then it restores the
// sibling and clears only its full-container-size sublayers (the dimming/backdrop view), which
// keeps the sheet card while removing the black cover. SWEETMTL_TREE=<depth> dumps the layer
// tree from the timer at 10 s and 24 s.
//
// =8 hid the y=44 leaves; the 24 s tree shows their backgroundColor is the monochrome color
// ( 0 0 ), fully transparent, so they were never the cover. =9 hid the huge 1125x2436 layers;
// they are shadows with the same transparent ( 0 0 ) color. Both results were negative.
//
// The real cover is the third sublayer of the map content container (375x812, masks 1): the
// container has the map hosting layer, the huge tile layer, and a third full-screen leaf with
// no contents and no background. The dump order is back-to-front, so that leaf draws over the
// map. It is not at y=44 and not huge, which is why =8/=9 never touched it. =12 hides every
// full-screen leaf that is a sibling of the map branch while walking up from the MetalLayer:
// the third leaf and the y=44 leaves go, the 178068 tile layer is skipped, and the map hosting
// layer, the controls branch (a sibling higher up) and the card (another branch) stay. =10
// instead makes the sheet's presentation container and its private dimming view transparent;
// =11 does both.
static __unsafe_unretained id gSheetTimerMapLayer;   // owned by the app's layer tree
static dispatch_source_t gSheetTimerSource;
static std::atomic<bool> gSheetTimerStarted;
static std::atomic<uint64_t> gSheetTimerTicks;
static std::atomic<uint64_t> gSheetTimerLogs;

static bool sheetCoverFrame(CGRect frame) {
 return frame.origin.y>=40 && frame.origin.y<100 && frame.size.height>=600 && frame.size.width>=300;
}
static void dumpSheetLayerTree(id layer,unsigned depth,unsigned maxDepth,unsigned *budget) {
 if(!layer || depth>maxDepth || *budget==0)return;
 --*budget;
 NSArray *sublayers=[layer valueForKey:@"sublayers"];
 const NSUInteger count=[sublayers isKindOfClass:[NSArray class]]?sublayers.count:0;
 NBLOG(@"native-metal: tree %u %@ frame %@ bounds %@ pos %@ hidden %@ opacity %@ opaque %@ masks %@ bg %@ contents %@ subs %lu",
       depth,NSStringFromClass([layer class]),layerValue(layer,@"frame"),layerValue(layer,@"bounds"),
       layerValue(layer,@"position"),layerValue(layer,@"hidden"),layerValue(layer,@"opacity"),
       layerValue(layer,@"opaque"),layerValue(layer,@"masksToBounds"),layerColor(layer),
       layerContents(layer),(unsigned long)count);
 if(!count)return;
 for(NSUInteger i=0;i<count && *budget>0;i++)dumpSheetLayerTree(sublayers[i],depth+1,maxDepth,budget);
}
static void dumpSheetTree(void) {
 const char *env=getenv("SWEETMTL_TREE");
 if(!env || !*env || *env=='0')return;
 unsigned maxDepth=(unsigned)atoi(env);
 if(maxDepth<1 || maxDepth>12)maxDepth=8;
 id root=gSheetTimerMapLayer;
 for(unsigned depth=0;depth<12 && root;depth++) {
  id superlayer=[root valueForKey:@"superlayer"];
  if(!superlayer)break;
  root=superlayer;
 }
 unsigned budget=800;
 NBLOG(@"native-metal: sheet tree dump depth %u root %@",maxDepth,root?NSStringFromClass([root class]):@"nil");
 dumpSheetLayerTree(root,0,maxDepth,&budget);
}
// The layer dump names the frames but not the views behind them. SWEETMTL_VIEWS=<depth> walks
// the window's UIView tree from the map layer's delegate and logs each view's window frame,
// hidden/alpha/background and backing layer class, then the view-controller chain and the
// presentation controller's detents. The map view's safe-area/edge insets are logged from its
// responder chain: a bottom inset as tall as the sheet is what would clip the map to the
// status bar even after every black cover layer is hidden.
typedef struct { double top,left,bottom,right; } NBInsets;
static NSString *rectText(CGRect r) {
 return [NSString stringWithFormat:@"{{%.0f, %.0f}, {%.0f, %.0f}}",r.origin.x,r.origin.y,r.size.width,r.size.height];
}
static id viewGet(id view,NSString *key) {
 return view && [view respondsToSelector:NSSelectorFromString(key)]?[view valueForKey:key]:nil;
}
static CGRect viewBounds(id view) {
 // CGRectZero is not visible through this file's includes; use a literal zero rect.
 CGRect zero={{0,0},{0,0}};
 if(!view || ![view respondsToSelector:NSSelectorFromString(@"bounds")])return zero;
 return ((CGRect(*)(id,SEL))objc_msgSend)(view,NSSelectorFromString(@"bounds"));
}
static CGRect viewFrameInWindow(id view,id window) {
 CGRect zero={{0,0},{0,0}};
 if(!view)return zero;
 SEL sel=NSSelectorFromString(@"convertRect:toView:");
 if(window && [view respondsToSelector:sel])
  return ((CGRect(*)(id,SEL,CGRect,id))objc_msgSend)(view,sel,viewBounds(view),window);
 return viewBounds(view);
}
static void logViewInsets(id view,NSString *key) {
 if(!view || ![view respondsToSelector:NSSelectorFromString(key)])return;
 NBInsets in=((NBInsets(*)(id,SEL))objc_msgSend)(view,NSSelectorFromString(key));
 NBLOG(@"native-metal: view %@ %@ %.1f %.1f %.1f %.1f",
       NSStringFromClass([view class]),key,in.top,in.left,in.bottom,in.right);
}
static void dumpViewTree(id view,unsigned depth,unsigned maxDepth,unsigned *budget,id window) {
 if(!view || depth>maxDepth || *budget==0)return;
 --*budget;
 id layer=viewGet(view,@"layer");
 NBLOG(@"native-metal: view %u %@ frame %@ hidden %@ alpha %@ bg %@ layer %@",
       depth,NSStringFromClass([view class]),rectText(viewFrameInWindow(view,window)),
       viewGet(view,@"hidden"),viewGet(view,@"alpha"),viewGet(view,@"backgroundColor"),
       layer?NSStringFromClass([layer class]):@"nil");
 NSArray *subs=viewGet(view,@"subviews");
 if([subs isKindOfClass:[NSArray class]])
  for(NSUInteger i=0;i<subs.count && *budget>0;i++)dumpViewTree(subs[i],depth+1,maxDepth,budget,window);
}
static void dumpViewControllerTree(id vc,unsigned depth,unsigned maxDepth,unsigned *budget) {
 if(!vc || depth>maxDepth || *budget==0)return;
 --*budget;
 id view=viewGet(vc,@"view");
 id pc=viewGet(vc,@"presentationController");
 NBLOG(@"native-metal: vc %u %@ view %@ pc %@ detents %@ selected %@",
       depth,NSStringFromClass([vc class]),view?rectText(viewBounds(view)):@"nil",
       pc?NSStringFromClass([pc class]):@"nil",pc?viewGet(pc,@"detents"):@"nil",
       pc?viewGet(pc,@"selectedDetentIdentifier"):@"nil");
 NSArray *kids=viewGet(vc,@"childViewControllers");
 if([kids isKindOfClass:[NSArray class]])for(id k in kids)dumpViewControllerTree(k,depth+1,maxDepth,budget);
 id presented=viewGet(vc,@"presentedViewController");
 if(presented)dumpViewControllerTree(presented,depth+1,maxDepth,budget);
}
static void dumpSheetViews(void) {
 const char *env=getenv("SWEETMTL_VIEWS");
 if(!env || !*env || *env=='0')return;
 unsigned maxDepth=(unsigned)atoi(env);
 if(maxDepth<1 || maxDepth>10)maxDepth=8;
 id mapLayer=gSheetTimerMapLayer;
 id mapView=viewGet(mapLayer,@"delegate");
 id window=viewGet(mapView,@"window");
 if(!window) {
  Class app=NSClassFromString(@"UIApplication");
  id shared=app?((id(*)(id,SEL))objc_msgSend)(app,NSSelectorFromString(@"sharedApplication")):nil;
  window=viewGet(shared,@"keyWindow");
 }
 NBLOG(@"native-metal: sheet views map %@ window %@",
       mapView?NSStringFromClass([mapView class]):@"nil",window?NSStringFromClass([window class]):@"nil");
 if(window) {
  unsigned budget=400;
  dumpViewTree(window,0,maxDepth,&budget,window);
  unsigned vcbudget=80;
  dumpViewControllerTree(viewGet(window,@"rootViewController"),0,8,&vcbudget);
 }
 id chain=mapView;
 for(unsigned i=0;i<10 && chain;i++) {
  NBLOG(@"native-metal: map responder %u %@",i,NSStringFromClass([chain class]));
  logViewInsets(chain,@"safeAreaInsets");
  logViewInsets(chain,@"additionalSafeAreaInsets");
  logViewInsets(chain,@"edgeInsets");
  chain=viewGet(chain,@"nextResponder");
 }
}
// =10 is the container fix: the sheet's presentation container is full-screen and opaque, and
// its backing store is black even though its backgroundColor is none. Hide the private dimming
// view and make the container's view/layer transparent, leaving the card (a subview) alone.
// The map's own window/root view is never touched: only UIPresentationController containers are.
static void clearPresentationController(id pc,unsigned depth) {
 if(!pc)return;
 id container=viewGet(pc,@"containerView");
 id presented=viewGet(pc,@"presentedView");
 id dimming=nil;
 @try { dimming=[pc valueForKey:@"dimmingView"]; } @catch(id exception) { dimming=nil; }
 static std::atomic<uint64_t> pcLogs;
 if(pcLogs.fetch_add(1)<24)
  NBLOG(@"native-metal: sheet pc %u %@ container %@ %@ dimming %@ %@ presented %@ %@",
        depth,NSStringFromClass([pc class]),
        container?NSStringFromClass([container class]):@"nil",
        container?rectText(viewFrameInWindow(container,nil)):@"nil",
        dimming?NSStringFromClass([dimming class]):@"nil",
        dimming?rectText(viewFrameInWindow(dimming,nil)):@"nil",
        presented?NSStringFromClass([presented class]):@"nil",
        presented?rectText(viewFrameInWindow(presented,nil)):@"nil");
 if(container) {
  ((void(*)(id,SEL,id))objc_msgSend)(container,NSSelectorFromString(@"setBackgroundColor:"),nil);
  ((void(*)(id,SEL,BOOL))objc_msgSend)(container,NSSelectorFromString(@"setOpaque:"),NO);
  id layer=viewGet(container,@"layer");
  if(layer) {
   ((void(*)(id,SEL,id))objc_msgSend)(layer,NSSelectorFromString(@"setBackgroundColor:"),nil);
   ((void(*)(id,SEL,BOOL))objc_msgSend)(layer,NSSelectorFromString(@"setOpaque:"),NO);
   ((void(*)(id,SEL,id))objc_msgSend)(layer,NSSelectorFromString(@"setContents:"),nil);
  }
 }
 if(dimming) {
  ((void(*)(id,SEL,BOOL))objc_msgSend)(dimming,NSSelectorFromString(@"setHidden:"),YES);
  ((void(*)(id,SEL,double))objc_msgSend)(dimming,NSSelectorFromString(@"setAlpha:"),0.0);
 }
}
static void clearPresentationFromVC(id vc,unsigned depth,unsigned *budget) {
 if(!vc || depth>8 || *budget==0)return;
 --*budget;
 clearPresentationController(viewGet(vc,@"presentationController"),depth);
 NSArray *kids=viewGet(vc,@"childViewControllers");
 if([kids isKindOfClass:[NSArray class]])
  for(id kid in kids)clearPresentationFromVC(kid,depth+1,budget);
 id presented=viewGet(vc,@"presentedViewController");
 if(presented)clearPresentationFromVC(presented,depth+1,budget);
}
static void clearSheetPresentation(void) {
 id mapView=viewGet(gSheetTimerMapLayer,@"delegate");
 id window=viewGet(mapView,@"window");
 if(!window) {
  Class app=NSClassFromString(@"UIApplication");
  id shared=app?((id(*)(id,SEL))objc_msgSend)(app,NSSelectorFromString(@"sharedApplication")):nil;
  window=viewGet(shared,@"keyWindow");
 }
 id root=viewGet(window,@"rootViewController");
 if(!root)return;
 unsigned budget=64;
 clearPresentationFromVC(root,0,&budget);
}
static void clearSheetCoverDescendants(id layer,unsigned depth,unsigned *cleared) {
 if(!layer || depth>4)return;
 NSArray *sublayers=[layer valueForKey:@"sublayers"];
 if(![sublayers isKindOfClass:[NSArray class]])return;
 Class colorClass=NSClassFromString(@"UIColor");
 id clearColor=colorClass?((id(*)(id,SEL))objc_msgSend)(colorClass,NSSelectorFromString(@"clearColor")):nil;
 id clearCGColor=clearColor?((id(*)(id,SEL))objc_msgSend)(clearColor,NSSelectorFromString(@"CGColor")):nil;
 for(id sublayer in sublayers) {
  NSValue *frameValue=[sublayer valueForKey:@"frame"];
  CGRect frame={{0,0},{0,0}};
  if([frameValue isKindOfClass:[NSValue class]])[frameValue getValue:&frame];
  if(frame.size.width>=300 && frame.size.height>=600) {
   if(clearCGColor)((void(*)(id,SEL,id))objc_msgSend)(sublayer,NSSelectorFromString(@"setBackgroundColor:"),clearCGColor);
   ((void(*)(id,SEL,id))objc_msgSend)(sublayer,NSSelectorFromString(@"setContents:"),nil);
   ((void(*)(id,SEL,BOOL))objc_msgSend)(sublayer,NSSelectorFromString(@"setOpaque:"),NO);
   ++*cleared;
   if(gSheetTimerLogs.fetch_add(1)<12)
    NBLOG(@"native-metal: sheet timer cleared depth %u %@ frame %@ bg %@ contents %@",
          depth,NSStringFromClass([sublayer class]),layerValue(sublayer,@"frame"),layerColor(sublayer),layerContents(sublayer));
  }
  clearSheetCoverDescendants(sublayer,depth+1,cleared);
 }
}
static void hideSheetBackdropLeaves(id layer,unsigned depth,unsigned *hidden) {
 if(!layer || depth>12)return;
 NSArray *sublayers=[layer valueForKey:@"sublayers"];
 const NSUInteger count=[sublayers isKindOfClass:[NSArray class]]?sublayers.count:0;
 if(count==0) {
  NSValue *frameValue=[layer valueForKey:@"frame"];
  CGRect frame={{0,0},{0,0}};
  if([frameValue isKindOfClass:[NSValue class]])[frameValue getValue:&frame];
  if(frame.origin.y>=40 && frame.origin.y<100 && frame.size.width>=300 && frame.size.height>=200) {
   ((void(*)(id,SEL,BOOL))objc_msgSend)(layer,NSSelectorFromString(@"setHidden:"),YES);
   ++*hidden;
   if(gSheetTimerLogs.fetch_add(1)<16)
    NBLOG(@"native-metal: sheet timer hid leaf depth %u %@ frame %@ bg %@ contents %@",
          depth,NSStringFromClass([layer class]),layerValue(layer,@"frame"),layerColor(layer),layerContents(layer));
  }
  return;
 }
 for(NSUInteger i=0;i<count;i++)hideSheetBackdropLeaves(sublayers[i],depth+1,hidden);
}
// The map content container (375x812, masks 1) has three sublayers: the map hosting layer, the
// huge tile layer, and a third full-screen leaf with no contents. The dump order is back-to-front,
// so that third leaf draws over the map. It is not at y=44 and not huge, so =8/=9 never touched
// it. =12 hides every full-screen leaf that is a sibling of the map branch, walking up from the
// MetalLayer: the third leaf and the y=44 leaves go, the 178068 tile layer is skipped, and the
// map hosting layer, the controls branch (a sibling higher up) and the card (another branch)
// stay.
static void hideMapOverlaySiblings(id mapLayer,unsigned *hidden) {
 id layer=mapLayer;
 for(unsigned depth=0;depth<16 && layer;depth++) {
  id parent=[layer valueForKey:@"superlayer"];
  if(!parent)break;
  NSArray *sublayers=[parent valueForKey:@"sublayers"];
  if([sublayers isKindOfClass:[NSArray class]] && sublayers.count>1) {
   NSValue *parentFrameValue=[parent valueForKey:@"frame"];
   CGRect parentFrame={{0,0},{0,0}};
   if([parentFrameValue isKindOfClass:[NSValue class]])[parentFrameValue getValue:&parentFrame];
   if(parentFrame.size.width>=300 && parentFrame.size.height>=600) {
    for(id sibling in sublayers) {
     if(sibling==layer)continue;
     NSValue *frameValue=[sibling valueForKey:@"frame"];
     CGRect frame={{0,0},{0,0}};
     if([frameValue isKindOfClass:[NSValue class]])[frameValue getValue:&frame];
     NSArray *kids=[sibling valueForKey:@"sublayers"];
     const NSUInteger kidCount=[kids isKindOfClass:[NSArray class]]?kids.count:0;
     // Skip the 178068x178068 tile layer: it is the map's tile store, not a cover. The
     // third leaf is a normal full-screen layer (375x812), and so are the y=44 leaves.
     if(kidCount==0 && frame.size.width>=300 && frame.size.height>=600 &&
        frame.size.width<=2000 && frame.size.height<=3000) {
      ((void(*)(id,SEL,BOOL))objc_msgSend)(sibling,NSSelectorFromString(@"setHidden:"),YES);
      ++*hidden;
      if(gSheetTimerLogs.fetch_add(1)<24) {
       id delegate=[sibling valueForKey:@"delegate"];
       NBLOG(@"native-metal: sheet timer hid map overlay depth %u %@ frame %@ bg %@ contents %@ delegate %@",
             depth,NSStringFromClass([sibling class]),layerValue(sibling,@"frame"),
             layerColor(sibling),layerContents(sibling),
             delegate?NSStringFromClass([delegate class]):@"nil");
      }
     }
    }
   }
  }
  layer=parent;
 }
}
static void hideSheetCoverLayers(id layer,unsigned depth,unsigned *hidden) {
 if(!layer || depth>14)return;
 NSArray *sublayers=[layer valueForKey:@"sublayers"];
 const NSUInteger count=[sublayers isKindOfClass:[NSArray class]]?sublayers.count:0;
 NSValue *frameValue=[layer valueForKey:@"frame"];
 CGRect frame={{0,0},{0,0}};
 if([frameValue isKindOfClass:[NSValue class]])[frameValue getValue:&frame];
 id color=[layer respondsToSelector:NSSelectorFromString(@"backgroundColor")]?[layer valueForKey:@"backgroundColor"]:nil;
 const bool leafCover=count==0 && frame.origin.y>=40 && frame.origin.y<100 &&
   frame.size.width>=300 && frame.size.height>=200;
 const bool hugeCover=frame.size.width>=900 && frame.size.height>=1800 && color;
 if(leafCover || hugeCover) {
  ((void(*)(id,SEL,BOOL))objc_msgSend)(layer,NSSelectorFromString(@"setHidden:"),YES);
  ++*hidden;
  if(gSheetTimerLogs.fetch_add(1)<24) {
   id delegate=[layer valueForKey:@"delegate"];
   NBLOG(@"native-metal: sheet timer hid cover depth %u %@ frame %@ bg %@ delegate %@",
         depth,NSStringFromClass([layer class]),layerValue(layer,@"frame"),layerColor(layer),
         delegate?NSStringFromClass([delegate class]):@"nil");
  }
 }
 if(!count)return;
 for(NSUInteger i=0;i<count;i++)hideSheetCoverLayers(sublayers[i],depth+1,hidden);
}
static void sheetTimerTick(void) {
 const char *value=getenv("SWEETMTL_SHEETFIX");
 if(!value || !*value)return;
 const int mode=atoi(value);
 if(mode!=7 && mode!=8 && mode!=9 && mode!=10 && mode!=11 && mode!=12)return;
 id mapLayer=gSheetTimerMapLayer;
 if(!mapLayer)return;
 const uint64_t tick=gSheetTimerTicks.fetch_add(1);
 if(mode>=8) {
  id root=mapLayer;
  for(unsigned depth=0;depth<16 && root;depth++) {
   id superlayer=[root valueForKey:@"superlayer"];
   if(!superlayer)break;
   root=superlayer;
  }
  unsigned hidden=0;
  if(mode==8)hideSheetBackdropLeaves(root,0,&hidden);
  else hideSheetCoverLayers(root,0,&hidden);
  unsigned overlay=0;
  if(mode==11 || mode==12)hideMapOverlaySiblings(mapLayer,&overlay);
  if(mode==10 || mode==11)clearSheetPresentation();
  Class transaction=NSClassFromString(@"CATransaction");
  if(transaction)((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"flush"));
  if(tick==0 || tick==40 || tick==96)
   NBLOG(@"native-metal: sheet timer hide-only tick %llu mode %d hidden %u overlay %u",
         (unsigned long long)tick,mode,hidden,overlay);
  if(tick==40 || tick==96) {
   dumpSheetTree();
   dumpSheetViews();
  }
  return;
 }
 const bool hidePhase=tick<48;
 id layer=mapLayer;
 for(unsigned depth=0;depth<8 && layer;depth++) {
  id superlayer=[layer valueForKey:@"superlayer"];
  if(!superlayer)break;
  NSArray *siblings=[superlayer valueForKey:@"sublayers"];
  if([siblings isKindOfClass:[NSArray class]]) {
   for(NSUInteger i=0;i<siblings.count;i++) {
    id sibling=siblings[i];
    if(sibling==layer)continue;
    NSValue *frameValue=[sibling valueForKey:@"frame"];
    if(![frameValue isKindOfClass:[NSValue class]])continue;
    CGRect frame={{0,0},{0,0}};[frameValue getValue:&frame];
    if(!sheetCoverFrame(frame))continue;
    if(hidePhase) {
     ((void(*)(id,SEL,BOOL))objc_msgSend)(sibling,NSSelectorFromString(@"setHidden:"),YES);
     if(tick==0 && gSheetTimerLogs.fetch_add(1)<12)
      NBLOG(@"native-metal: sheet timer hide depth %u index %lu %@ frame %@",
            depth,(unsigned long)i,NSStringFromClass([sibling class]),layerValue(sibling,@"frame"));
    } else {
     ((void(*)(id,SEL,BOOL))objc_msgSend)(sibling,NSSelectorFromString(@"setHidden:"),NO);
     unsigned cleared=0;
     clearSheetCoverDescendants(sibling,0,&cleared);
     if(tick==48 && gSheetTimerLogs.fetch_add(1)<12)
      NBLOG(@"native-metal: sheet timer clear depth %u index %lu %@ frame %@ cleared %u",
            depth,(unsigned long)i,NSStringFromClass([sibling class]),layerValue(sibling,@"frame"),cleared);
    }
   }
  }
  layer=superlayer;
 }
 Class transaction=NSClassFromString(@"CATransaction");
 if(transaction)((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"flush"));
 if(tick==40 || tick==96)dumpSheetTree();
}
static void startSheetFixTimer(id drawable) {
 const char *value=getenv("SWEETMTL_SHEETFIX");
 if(!value || !*value)return;
 const int mode=atoi(value);
 if(mode!=7 && mode!=8 && mode!=9 && mode!=10 && mode!=11 && mode!=12)return;
 id layer=[drawable valueForKey:@"layer"];
 if(!layer)return;
 gSheetTimerMapLayer=layer;   // the first present can be a launch snapshot; follow later presents
 if(gSheetTimerStarted.exchange(true))return;
 dispatch_queue_t queue=dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT,0);
 gSheetTimerSource=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,queue);
 if(!gSheetTimerSource)return;
 dispatch_source_set_timer(gSheetTimerSource,dispatch_time(DISPATCH_TIME_NOW,0),250ull*NSEC_PER_MSEC,50ull*NSEC_PER_MSEC);
 dispatch_source_set_event_handler(gSheetTimerSource,^{
  if(gSheetTimerTicks.load()>600){dispatch_source_cancel(gSheetTimerSource);return;}
  sheetTimerTick();
 });
 dispatch_resume(gSheetTimerSource);
}
static void fixSheetCover(id drawable) {
 const char *value=getenv("SWEETMTL_SHEETFIX");
 if(!value || !*value || *value=='0')return;
 startSheetFixTimer(drawable);
 const int mode=atoi(value);
 if(mode==7 || mode==8 || mode==9 || mode==10 || mode==11 || mode==12)return;   // the timer owns these modes
 static std::atomic<uint64_t> logs;
 id layer=[drawable valueForKey:@"layer"];
 for(unsigned depth=0;depth<8 && layer;depth++) {
  id superlayer=[layer valueForKey:@"superlayer"];
  if(!superlayer)break;
  NSArray *siblings=[superlayer valueForKey:@"sublayers"];
  if([siblings isKindOfClass:[NSArray class]]) {
   for(NSUInteger i=0;i<siblings.count;i++) {
    id sibling=siblings[i];
    if(sibling==layer)continue;
    NSValue *frameValue=[sibling valueForKey:@"frame"];
    if(![frameValue isKindOfClass:[NSValue class]])continue;
    CGRect frame={{0,0},{0,0}};[frameValue getValue:&frame];
    // The cover is the sheet container: starts at the status bar bottom, is wide and tall,
    // and is a sibling above the map branch (which starts at y=0).
    if(frame.origin.y<40 || frame.origin.y>=100 || frame.size.height<600 || frame.size.width<300)continue;
    if(value[0]=='2') {
     ((void(*)(id,SEL,BOOL))objc_msgSend)(sibling,NSSelectorFromString(@"setHidden:"),YES);
     if(logs++<12)NBLOG(@"native-metal: sheet cover hidden depth %u index %lu %@ frame %@ contents %@",
       depth,(unsigned long)i,NSStringFromClass([sibling class]),layerValue(sibling,@"frame"),layerContents(sibling));
    } else {
     Class colorClass=NSClassFromString(@"UIColor");
     id clearColor=colorClass?((id(*)(id,SEL))objc_msgSend)(colorClass,NSSelectorFromString(@"clearColor")):nil;
     id clearCGColor=clearColor?((id(*)(id,SEL))objc_msgSend)(clearColor,NSSelectorFromString(@"CGColor")):nil;
     if(clearCGColor)((void(*)(id,SEL,id))objc_msgSend)(sibling,NSSelectorFromString(@"setBackgroundColor:"),clearCGColor);
     ((void(*)(id,SEL,id))objc_msgSend)(sibling,NSSelectorFromString(@"setContents:"),nil);
     ((void(*)(id,SEL,BOOL))objc_msgSend)(sibling,NSSelectorFromString(@"setOpaque:"),NO);
     if(logs++<12)NBLOG(@"native-metal: sheet cover cleared depth %u index %lu %@ frame %@ contents %@",
       depth,(unsigned long)i,NSStringFromClass([sibling class]),layerValue(sibling,@"frame"),layerContents(sibling));
    }
   }
  }
  layer=superlayer;
 }
 // The sheet layer may have an outer transaction open on the app's thread; flush is what
 // actually sends the cleared geometry to the render server.
 Class transaction=NSClassFromString(@"CATransaction");
 if(transaction)((void(*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"flush"));
}
static void raiseMapLayer(id drawable) {
 const char *value=getenv("SWEETMTL_Z");
 if(!value || !*value || *value=='0')return;
 id layer=[drawable valueForKey:@"layer"];
 if(!layer)return;
 ((void(*)(id,SEL,CGFloat))objc_msgSend)(layer,NSSelectorFromString(@"setZPosition:"),(CGFloat)100);
 static std::atomic<uint64_t> logs;
 if(logs++<4) NBLOG(@"native-metal: raised map layer zPosition 100");
}
// A layer with presentsWithTransaction expects the present in a Core Animation transaction. The
// app's transaction has usually committed by the time the GPU finishes, so a completion-thread
// present can be dropped; a background transaction or the main queue gives it one. The env file
// selects a mode so one build can test all of them: immediate, deferred, transaction or main.
enum PresentMode { PresentImmediate,PresentDeferred,PresentTransaction,PresentMain,PresentWait };
static BOOL drawablePresentsWithTransaction(id drawable) {
 id layer=[drawable valueForKey:@"layer"];
 if(![layer respondsToSelector:NSSelectorFromString(@"presentsWithTransaction")])return NO;
 return [[layer valueForKey:@"presentsWithTransaction"] boolValue];
}
static PresentMode presentModeForDrawable(id drawable) {
 const char *value=getenv("SWEETMTL_PRESENT");
 if(value) {
  if(!strcmp(value,"immediate"))return PresentImmediate;
  if(!strcmp(value,"deferred"))return PresentDeferred;
  if(!strcmp(value,"transaction"))return PresentTransaction;
  if(!strcmp(value,"main"))return PresentMain;
  if(!strcmp(value,"wait"))return PresentWait;
 }
 // A deferred present runs on the command buffer's completion thread, where the window server
 // did not consume the frame in this environment. A CATransaction around the present is what
 // makes the handoff work; SWEETMTL_PRESENT=deferred keeps the old path for A/B.
 return drawablePresentsWithTransaction(drawable)?PresentWait:PresentTransaction;
}
static const char *presentModeName(PresentMode mode) {
 return mode==PresentImmediate?"immediate":mode==PresentTransaction?"transaction":mode==PresentMain?"main":mode==PresentWait?"wait":"deferred";
}
// SWEETMTL_HOLD=<ms> keeps the app's thread in presentDrawable after the real present, so the
// drawable cannot come back from nextDrawable and be cleared before the window server samples it.
// A test knob, not a fix: it trades frame rate for a stable handoff.
static int presentHoldMs(void) {
 static int hold=-1;
 if(hold<0) {
  const char *value=getenv("SWEETMTL_HOLD");
  hold=value?atoi(value):0;
  if(hold<0)hold=0;
 }
 return hold;
}
// Maps alternates map frames with uniform background clears on the same CAMetalLayer. The app then
// goes idle, so whichever frame is presented last is what the window server keeps sampling: a clear
// leaves the map black even though the previous frame held the map. SWEETMTL_MAPKEEP=1 probes the
// completed drawable, retains the last map-coloured one and skips presenting a uniform clear, so the
// layer's image queue keeps the map. Only meaningful with SWEETMTL_PRESENT=wait, where the GPU work is
// complete before the probe runs.
static id gLastMapDrawable;
static std::atomic<uint64_t> gMapKeepLogs;
static bool mapKeepEnabled(void) {
 static int enabled=-1;
 if(enabled<0) {
  const char *value=getenv("SWEETMTL_MAPKEEP");
  const char *name=getprogname();
  // Never filter the compositor's own display presents: only the app's map layer alternates clears.
  const bool compositor=name && (!strcmp(name,"backboardd") || !strcmp(name,"SpringBoard"));
  enabled=value && *value && *value!='0' && !compositor;
 }
 return enabled!=0;
}
static bool mapKeepSkipPresent(id drawable) {
 if(!mapKeepEnabled())return false;
 IOSurfaceRef surface=drawableSurface(drawable);
 if(!surface)return false;
 if(IOSurfaceGetWidth(surface)!=1125 || IOSurfaceGetHeight(surface)!=2436)return false;
 double mean[3]={-1,-1,-1};
 if(!surfaceMean(surface,mean))return false;
 const uint64_t n=gMapKeepLogs++;
 if(mean[0]>80.0) {
  gLastMapDrawable=drawable;
  if(n<12)NBLOG(@"native-metal: mapkeep map surface %u mean %.1f %.1f %.1f",IOSurfaceGetID(surface),mean[0],mean[1],mean[2]);
  return false;
 }
 if(!gLastMapDrawable)return false;
 if(n<12)NBLOG(@"native-metal: mapkeep skip grey surface %u mean %.1f %.1f %.1f",IOSurfaceGetID(surface),mean[0],mean[1],mean[2]);
 return true;
}
// Core Animation transactions are per-thread; a completion thread has no run loop to commit an
// implicit one, so an explicit begin/commit is what lets a presentsWithTransaction layer update.
static void presentInTransaction(void (^present)(void)) {
 Class transaction=NSClassFromString(@"CATransaction");
 if(!transaction){present();return;}
 ((void (*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"begin"));
 ((void (*)(id,SEL,BOOL))objc_msgSend)(transaction,NSSelectorFromString(@"setDisableActions:"),YES);
 present();
 ((void (*)(id,SEL))objc_msgSend)(transaction,NSSelectorFromString(@"commit"));
}
// The layer asks Core Animation to present inside the app's transaction. Clearing the flag makes
// CA sample the drawable on its own schedule; SWEETMTL_TX=0 A/Bs the transaction handoff without
// changing the app's present calls.
static void maybeClearPresentsWithTransaction(id drawable) {
 const char *value=getenv("SWEETMTL_TX");
 if(!value || strcmp(value,"0"))return;
 id layer=[drawable valueForKey:@"layer"];
 if(!layer)return;
 static std::once_flag once;
 std::call_once(once,[layer]{
  SEL setter=NSSelectorFromString(@"setPresentsWithTransaction:");
  if([layer respondsToSelector:setter]) {
   ((void(*)(id,SEL,BOOL))objc_msgSend)(layer,setter,NO);
   NBLOG(@"native-metal: cleared presentsWithTransaction on %@",NSStringFromClass([layer class]));
  }
 });
}
static void presentDrawableDirect(id drawable,const char *kind,void (^present)(void)) {
 const uint32_t surface=drawableSurfaceID(drawable);
 maybeClearPresentsWithTransaction(drawable);
 const uint64_t presentCount=gDirectPresents++;
 const uint32_t resolved=gLastResolveSurface.load();
 const BOOL main=[NSThread isMainThread];
 const PresentMode mode=presentModeForDrawable(drawable);
 if(presentCount<8)fixHostingContext(drawable);
 if(presentCount<120)fixSheetCover(drawable);
 if(presentCount==0){logDrawableLayer(drawable);logLayerChain(drawable);logAppWindows();logBackingStore(drawable);logHostingContext(drawable);logLayerPresentation(drawable);}
 else if(presentCount<600 ? presentCount%30==29 : presentCount%600==599)logLayerPresentation(drawable);
 // Launch animations can be added after the first frame; keep clearing them for the first few
 // seconds so the test does not depend on when the map view's expansion animation was installed.
 if(presentCount<300)killLayerAnimations(drawable);
 if(presentCount<600)killGeometryAnimations(drawable);
 if(presentCount<4) {
  clearMapBackdrop(drawable);
  raiseMapLayer(drawable);
 }
 // Push the model geometry to the render server on the first two frames, before the app's own
 // transaction can leave it at the launch frame's 44 pt. The change has to span two presents so
 // Core Animation does not coalesce it back to the value the render server already has.
 // SWEETMTL_SNAPEVERY repeats it for a render server that the location alert resets.
 const int snapEvery=snapEveryPresents();
 if(snapEvery>0) {
  const uint64_t phase=presentCount%(uint64_t)snapEvery;
  if(phase<2)snapLayerGeometry(drawable,phase);
 } else if(presentCount<2)snapLayerGeometry(drawable,presentCount);
 mainThreadSnap(drawable,presentCount);
 if(presentCount<5 || presentCount%300==299)logDrawableLayer(drawable);
 NBCommandBuffer *commandBuffer=surface?surfaceCommand(surface):nil;
 const char *placement=mode==PresentWait?"waited on the app's thread":commandBuffer?"deferred to completion":"immediate";
 if(presentCount<8 || presentCount%300==299)
  NBLOG(@"native-metal: drawable direct %s %@ surface %u last resolve %u callerMain %d mode %s (%s)",kind,NSStringFromClass([drawable class]),surface,resolved,main?1:0,presentModeName(mode),placement);
 if(surface!=resolved && gPresentSurfaceMismatches++<8)
  NBLOG(@"native-metal: presented surface %u differs from the last resolve surface %u",surface,resolved);
 const bool queueLog=presentCount<8 || presentCount%60==59;
 void (^afterPresent)(void)=^{
  present();
  if(presentCount<8) {
   id layer=[drawable valueForKey:@"layer"];
   NBLOG(@"native-metal: present %llu layer contents after %@",presentCount,layerContents(layer));
  }
  if(queueLog)logImageQueue(layerContentsValue([drawable valueForKey:@"layer"]),"after present");
 };
 void (^show)(void)=afterPresent;
 if(mode==PresentTransaction)show=^{presentInTransaction(afterPresent);};
 else if(mode==PresentMain)show=^{
  if([NSThread isMainThread])afterPresent();
  else dispatch_async(dispatch_get_main_queue(),afterPresent);
 };
 if(commandBuffer)[commandBuffer addDrawable:drawable];
 // Waiting on the app's own thread keeps the drawable out of the pool until the real present has
 // run: otherwise the app can get the same surface from nextDrawable and clear it while the window
 // server still samples the frame, which shows up as black frames with a moving fragment.
 if(mode==PresentWait) {
  if(commandBuffer) {
   [commandBuffer waitUntilCompleted];
   if(presentCount<8)NBLOG(@"native-metal: present %llu waited for command buffer completion",presentCount);
  } else if(presentCount<8) {
   NBLOG(@"native-metal: present %llu had no command buffer to wait for",presentCount);
  }
  if(mapKeepSkipPresent(drawable))return;
  afterPresent();
  const int hold=strcmp(getprogname(),"backboardd")?presentHoldMs():0;
  if(hold>0) {
   if(presentCount<8)NBLOG(@"native-metal: present %llu holding %d ms",presentCount,hold);
   usleep((useconds_t)hold*1000);
   if(queueLog)logImageQueue(layerContentsValue([drawable valueForKey:@"layer"]),"after hold");
  }
  return;
 }
 if(mode==PresentImmediate){afterPresent();return;}
 if(commandBuffer)[commandBuffer queuePresentation:show];else show();
}
// The layer's nextDrawable says whether the app still gets a drawable from CoreAnimation's
// three-deep pool; a nil after the first frames means a deferred present never returned one.
static IMP gOriginalNextDrawable;
static std::atomic<uint64_t> gNextDrawables;
static id layerNextDrawable(id self, SEL _cmd) {
 id drawable=((id(*)(id,SEL))gOriginalNextDrawable)(self,_cmd);
 const uint32_t surface=drawable?drawableSurfaceID(drawable):0;
 const uint64_t n=gNextDrawables++;
 if(n<12 || !drawable || n%120==119)
  NBLOG(@"native-metal: nextDrawable %@ surface %u",drawable?NSStringFromClass([drawable class]):@"nil",surface);
 return drawable;
}
static void drawablePresent(id self, SEL _cmd) {
 presentDrawableDirect(self,"present",^{((void(*)(id,SEL))gOriginalDrawablePresent)(self,_cmd);});
}
static void drawablePresentAtTime(id self, SEL _cmd, CFTimeInterval time) {
 presentDrawableDirect(self,"present at time",^{((void(*)(id,SEL,CFTimeInterval))gOriginalDrawablePresentAtTime)(self,_cmd,time);});
}
static void drawablePresentAfterMinimumDuration(id self, SEL _cmd, CFTimeInterval duration) {
 presentDrawableDirect(self,"present after",^{((void(*)(id,SEL,CFTimeInterval))gOriginalDrawablePresentAfterMinimumDuration)(self,_cmd,duration);});
}
static void installDrawablePresentHooks(void) {
 Class layer=NSClassFromString(@"CAMetalLayer");
 if(layer){Method m=class_getInstanceMethod(layer,@selector(nextDrawable));if(m){gOriginalNextDrawable=method_getImplementation(m);method_setImplementation(m,(IMP)layerNextDrawable);}}
 Class cls=NSClassFromString(@"CAMetalDrawable");
 if(!cls){NBLOG(@"native-metal: CAMetalDrawable not loaded; direct presents are not logged");return;}
 Method m=class_getInstanceMethod(cls,@selector(present));
 if(m){gOriginalDrawablePresent=method_getImplementation(m);method_setImplementation(m,(IMP)drawablePresent);}
 m=class_getInstanceMethod(cls,@selector(presentAtTime:));
 if(m){gOriginalDrawablePresentAtTime=method_getImplementation(m);method_setImplementation(m,(IMP)drawablePresentAtTime);}
 m=class_getInstanceMethod(cls,@selector(presentAfterMinimumDuration:));
 if(m){gOriginalDrawablePresentAfterMinimumDuration=method_getImplementation(m);method_setImplementation(m,(IMP)drawablePresentAfterMinimumDuration);}
}
extern "C" id native_bridge_metal_open(const char *loader,const char *cache,uint64_t registryID,void (*missing)(const char *,const char *)) {
 if(gDeviceObject)return gDeviceObject;
 gMissing=missing;gInFlight=[NSMutableSet set];installDrawablePresentHooks();
 gDevice=nmb_device_open(loader,cache);
 if(!gDevice){NBLOG(@"native-metal: device refused: %s",nmb_last_error());return nil;}
 if(cache){gJournalPath=std::string(cache)+"/pipelines.log";gJournalBegan=nowUs();}
 char name[128]={};nmb_device_name(gDevice,name,sizeof name);gName=[NSString stringWithUTF8String:name];gRegistryID=registryID;
 // The target families supportsFamily: answers true, with the rows of Apple's tables the device does not meet in them (nmb_device_family_waivers).
 {char waived[4096]={};nmb_device_family_waivers(gDevice,waived,sizeof waived);
  for(char *line=waived,*next;*line;line=next){next=strchr(line,'\n');if(next)*next++=0;else next=line+strlen(line);journal(std::string("F ")+line);}}
 Class base=objc_getClass("_MTLDevice");
#if !TARGET_OS_IPHONE
 // Host instrument: on NSObject every selector a client sends that this file lacks reaches the missing hook, instead of the host's
 // own _MTLDevice implementation.
 if(getenv("NMB_DEVICE_BASE_NSOBJECT"))base=[NSObject class];
#endif
#if TARGET_OS_IPHONE
 // The dynamic subclass adds no instance variables, so any base size works (iPadOS 17.7.11: 536 bytes).
 if(!base){NBLOG(@"native-metal: no _MTLDevice");return nil;}
 NBLOG(@"native-metal: _MTLDevice is %zu bytes",class_getInstanceSize(base));
#endif
 if(!base)base=[NSObject class];
 Class cls=objc_allocateClassPair(base,"NativeBridgeMetalDevice",0);if(!cls)return nil;
 unsigned count=0;Method *methods=class_copyMethodList([NBDeviceMethods class],&count);
 for(unsigned i=0;i<count;i++)class_addMethod(cls,method_getName(methods[i]),method_getImplementation(methods[i]),method_getTypeEncoding(methods[i]));
 free(methods);installAnswers(cls);class_addProtocol(cls,@protocol(MTLDevice));
 // The original registration (_MTLAddDevice) asserts that a plugin's device conforms to Metal's private device protocol as well; the target's own
 // drivers get it from their IOGPU base class. Conformance only answers conformsToProtocol:, the methods are still looked up one by one.
 if(Protocol *spi=objc_getProtocol("MTLDeviceSPI"))class_addProtocol(cls,spi);
 // SweetMetal2: Metal checks textures against its private implementation protocol too, and NSLogs "texture is not a
 // MTLTextureImplementation." on every miss (~600 lines/s from backboardd while scrolling).
 {Protocol *tp=objc_getProtocol("MTLTextureImplementation");if(tp)class_addProtocol([NBTexture class],tp);
  NBLOG(@"native-metal: MTLTextureImplementation %s",tp?([NBTexture conformsToProtocol:tp]?"adopted":"not adopted"):"missing");}
 adoptMetalProtocols();
 objc_registerClassPair(cls);
 gDeviceObject=[cls new];
 return gDeviceObject;
}

// Bare AIR bitcode (no metallib wrapper), which Metal itself refuses: for the bridge's own fixtures only.
extern "C" id native_bridge_metal_library_with_air(const void *bytes,size_t length) {
 NmbLibrary *handle=gDevice?nmb_library_new(gDevice,bytes,length,true):nullptr;if(!handle)return nil;
 NBLibrary *library=[NBLibrary new];library.handle=handle;return library;
}
extern "C" bool native_bridge_metal_shader_cache_stats(NmbShaderCacheStats *out) {
 return gDevice && nmb_device_shader_cache_stats(gDevice,out);
}
extern "C" bool native_bridge_metal_work_stats(uint64_t out[10]) {
 return gDevice && nmb_device_work_stats(gDevice,out);
}

extern "C" size_t native_bridge_metal_status(char *out,size_t size) {
 std::lock_guard<std::mutex> lock(gProblemLock);
 return (size_t)snprintf(out,size,"c%llu/%llu d%llu p%llu x%llu R%llu D%llu F%llu M%llu C%llu B%llu %s | %s",(unsigned long long)gCommits.load(),(unsigned long long)gCommitFailures.load(),(unsigned long long)gCompleted.load(),
  (unsigned long long)gPipelines.load(),(unsigned long long)gProblems.load(),(unsigned long long)gPasses.load(),(unsigned long long)gDraws.load(),(unsigned long long)gFullScreenPasses.load(),(unsigned long long)(gBiggestPass.load()>>10),(unsigned long long)gDispatches.load(),(unsigned long long)gBlits.load(),gLastProblems[0],gLastProblems[1]);
}

static size_t native_bridge_metal_formats_locked(char *out,size_t size) {
 int n=snprintf(out,size,"tex x%llu f",(unsigned long long)gTextureRefusals.load());
 for(unsigned i=0;i<gFormatCount && n>0 && (size_t)n<size;i++)n+=snprintf(out+n,size-(size_t)n,"%u ",gFormats[i]);
 return n>0?(size_t)n:0;
}
// The benchmark's rows (native_bridge_metal_benchmark), kept for the telemetry table.
static std::mutex gBenchLock;
static char gBench[4][96];
static std::atomic<unsigned> gBenchRuns;
extern "C" size_t native_bridge_metal_benchmark(id device,const char *metallib,unsigned pairs,char *out,size_t size) {
 auto now=[]{return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);};
 // the first run fills rows 0-1 (Y, Y1), a later one rows 2-3 (Z, Z1), so a busy and an idle run are both kept
 const unsigned base=gBenchRuns++?2u:0u;
 auto put=[&](unsigned row,const char *format,auto... args){std::lock_guard<std::mutex> lock(gBenchLock);snprintf(gBench[base+row],sizeof gBench[base+row],format,args...);
  if(base)gBench[base+row][0]='Z';};
 // compute: a dependent integer chain (no memory), 100M steps
 uint64_t t=now(),x=0x9e3779b97f4a7c15ull;
 for(uint32_t i=0;i<100000000u;i++){x^=x<<13;x^=x>>7;x^=x<<17;}
 const uint64_t computeUs=(now()-t)/1000;
 // first touch: 32 MiB of fresh anonymous memory (the tablet's free memory is small), one store per 4 KiB page (the kernel's fault and zero-fill), then four memsets of it
 const size_t bytes=32u<<20;
 uint64_t faultUs=0,fillUs=0,shaUs=0;
 void *m=mmap(nullptr,bytes,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
 if(m!=MAP_FAILED) {
  volatile uint8_t *b=(volatile uint8_t *)m;
  t=now();for(size_t at=0;at<bytes;at+=4096)b[at]=1;faultUs=(now()-t)/1000;
  t=now();for(int k=0;k<4;k++)memset(m,k,bytes);fillUs=(now()-t)/1000;
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  t=now();CC_SHA256(m,(CC_LONG)(16u<<20),digest);shaUs=(now()-t)/1000;
  x^=digest[0];
  munmap(m,bytes);
 }
 put(0,"Y cpu=%llums(100M) fault=%lluus/32MiB=%lluns/pg fill=%lluMB/s sha=%lluMB/s %llx",(unsigned long long)(computeUs/1000),
  (unsigned long long)faultUs,(unsigned long long)(faultUs*1000/8192),(unsigned long long)(fillUs?4ull*32*1000000/fillUs:0),
  (unsigned long long)(shaUs?16ull*1000000/shaUs:0),(unsigned long long)(x&0xf));
 // pipelines: the host tool's pairs, in its order
 uint64_t made=0,refused=0,createUs=0,createMax=0,drawUs=0,drawMax=0,libraryUs=0;
 @autoreleasepool {
  id<MTLDevice> dev=(id<MTLDevice>)device;NSError *error=nil;
  t=now();
  id<MTLLibrary> qc=metallib?[dev newLibraryWithURL:[NSURL fileURLWithPath:@(metallib)] error:&error]:nil;
  libraryUs=(now()-t)/1000;
  if(qc) {
   NSArray<NSString *> *names=qc.functionNames;
   id<MTLCommandQueue> queue=[dev newCommandQueue];
   MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
   td.usage=MTLTextureUsageRenderTarget;
   id<MTLTexture> target=[dev newTextureWithDescriptor:td];
   id<MTLBuffer> zeros=[dev newBufferWithLength:65536 options:MTLResourceStorageModeShared];
   unsigned n=0;
   for(NSString *name in names) {
    if(n>=pairs)break;
    id<MTLFunction> f=[qc newFunctionWithName:name];
    if(f.functionType!=MTLFunctionTypeVertex)continue;
    NSString *fragmentName=[name stringByReplacingOccurrencesOfString:@"_vert_" withString:@"_frag_"];
    if([fragmentName isEqualToString:name] || ![names containsObject:fragmentName])continue;
    ++n;
    MTLRenderPipelineDescriptor *d=[MTLRenderPipelineDescriptor new];
    d.vertexFunction=f;d.fragmentFunction=[qc newFunctionWithName:fragmentName];
    d.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
    t=now();
    id<MTLRenderPipelineState> state=[dev newRenderPipelineStateWithDescriptor:d error:&error];
    const uint64_t took=(now()-t)/1000;
    if(!state){++refused;continue;}
    ++made;createUs+=took;createMax=std::max(createMax,took);
    t=now();
    MTLRenderPassDescriptor *pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=target;pass.colorAttachments[0].loadAction=MTLLoadActionClear;pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    id<MTLCommandBuffer> commands=[queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder=[commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:state];
    for(NSUInteger i=0;i<8;++i){[encoder setVertexBuffer:zeros offset:0 atIndex:i];[encoder setFragmentBuffer:zeros offset:0 atIndex:i];}
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];[commands commit];[commands waitUntilCompleted];
    const uint64_t drew=(now()-t)/1000;
    drawUs+=drew;drawMax=std::max(drawMax,drew);
   }
  }
 }
 put(1,"Y1 qc lib=%llums made=%llu refused=%llu create=%llums max=%llums draw=%llums max=%llums",(unsigned long long)(libraryUs/1000),
  (unsigned long long)made,(unsigned long long)refused,(unsigned long long)(createUs/1000),(unsigned long long)(createMax/1000),
  (unsigned long long)(drawUs/1000),(unsigned long long)(drawMax/1000));
 size_t at=0;
 if(out && size) {
  std::lock_guard<std::mutex> lock(gBenchLock);
  out[0]=0;for(unsigned r=base;r<base+2;r++)at+=(size_t)snprintf(out+at,size>at?size-at:0,"%s\n",gBench[r]);
 }
 return at;
}
// The telemetry table the plugin streams to the kernel's log: newline-separated rows of at most 90 characters.
extern "C" size_t native_bridge_metal_telemetry(char *out,size_t size) {
 size_t at=0;out[0]=0;
 auto row=[&](const char *format,auto... args){
  char text[200];int n=snprintf(text,sizeof text,format,args...);if(n<=0)return;if(n>90)n=90;
  if(at+(size_t)n+2>=size)return;memcpy(out+at,text,(size_t)n);at+=(size_t)n;out[at++]='\n';out[at]=0;};
 auto ms=[](uint64_t us){return (unsigned long long)(us/1000);};
 {std::lock_guard<std::mutex> lock(gBenchLock);for(unsigned r=0;r<4;r++)if(gBench[r][0])row("%.90s",gBench[r]);}
 row("S c%llu/%llu d%llu p%llu x%llu R%llu D%llu F%llu M%lluk C%llu B%llu",(unsigned long long)gCommits.load(),(unsigned long long)gCommitFailures.load(),
  (unsigned long long)gCompleted.load(),(unsigned long long)gPipelines.load(),(unsigned long long)gProblems.load(),(unsigned long long)gPasses.load(),
  (unsigned long long)gDraws.load(),(unsigned long long)gFullScreenPasses.load(),(unsigned long long)(gBiggestPass.load()>>10),
  (unsigned long long)gDispatches.load(),(unsigned long long)gBlits.load());
 // backboardd's display targets, read from the window server's own telemetry: map content here
 // with a grey screen points at scanout, not at the app or the compositor's input.
 IOSurfaceRef displays[4];unsigned displayCount;
 {std::lock_guard<std::mutex> lock(gDisplaySurfaceLock);displayCount=gDisplaySurfaceCount;
  for(unsigned i=0;i<displayCount;i++)displays[i]=gDisplaySurfaces[i];}
 for(unsigned i=0;i<displayCount;i++) {
  IOSurfaceRef surface=displays[i];
  const size_t width=IOSurfaceGetWidth(surface),height=IOSurfaceGetHeight(surface),pitch=IOSurfaceGetBytesPerRow(surface);
  const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(surface);
  if(!base || !width || !height || pitch<width*4)continue;
  // The compositor's GPU writes this surface; without invalidating the CPU's cache the probe
  // can read the stale pre-composite contents forever.
  sys_dcache_flush((void *)base,IOSurfaceGetAllocSize(surface));
  uint64_t sum[4]={0},samples=0;
  for(size_t y=0;y<height;y+=32)for(size_t x=0;x<width;x+=32){
   const uint8_t *p=base+y*pitch+x*4;
   sum[0]+=p[0];sum[1]+=p[1];sum[2]+=p[2];sum[3]+=p[3];samples++;
  }
  const uint8_t *center=base+(height/2)*pitch+(width/2)*4;
  const uint8_t *top=base+(height/8)*pitch+(width/2)*4;
  row("D display %u id %u mean %.1f %.1f %.1f center %u,%u,%u upper %u,%u,%u",i,IOSurfaceGetID(surface),
      sum[0]/(double)samples,sum[1]/(double)samples,sum[2]/(double)samples,
      center[0],center[1],center[2],top[0],top[1],top[2]);
  // A sparse hash says which of the four surfaces the compositor is actually updating: the stale
  // pair stays constant while the live pair changes on a pan, even when both have some content.
  uint32_t hash=2166136261u;
  for(size_t y=0;y<height;y+=64)for(size_t x=0;x<width;x+=64) {
   const uint8_t *p=base+y*pitch+x*4;
   hash=(hash^p[0])*16777619u;hash=(hash^p[1])*16777619u;hash=(hash^p[2])*16777619u;
  }
  static uint32_t lastHash[4];static bool haveHash[4];
  const bool changed=haveHash[i] && lastHash[i]!=hash;
  lastHash[i]=hash;haveHash[i]=true;
  row("H display %u id %u hash %08x chg %d",i,IOSurfaceGetID(surface),hash,changed?1:0);
  // 4x4 luminance grid: a map piece at 1/3 scale lights one cell, a full map lights every cell.
  uint32_t grid[16]={0};
  for(unsigned gy=0;gy<4;gy++)for(unsigned gx=0;gx<4;gx++) {
   const size_t x0=width*gx/4,x1=width*(gx+1)/4,y0=height*gy/4,y1=height*(gy+1)/4;
   uint64_t cell=0,cellSamples=0;
   for(size_t y=y0;y<y1;y+=16)for(size_t x=x0;x<x1;x+=16) {
    const uint8_t *p=base+y*pitch+x*4;
    cell+=(uint32_t)p[0]+p[1]+p[2];cellSamples+=3;
   }
   grid[gy*4+gx]=cellSamples?(uint32_t)(cell/cellSamples):0;
  }
  row("G display %u grid %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x",i,
      grid[0],grid[1],grid[2],grid[3],grid[4],grid[5],grid[6],grid[7],
      grid[8],grid[9],grid[10],grid[11],grid[12],grid[13],grid[14],grid[15]);
  // The exact pixels, for measuring the piece offline instead of inferring it from three samples.
  // One surface per 10 s in turn, so the black live pair is dumped as well as the bright stale one.
  const char *dumpEnv=getenv("SWEETMTL_DUMP_DISPLAY");
  if(dumpEnv && *dumpEnv!='0' && !strcmp(getprogname(),"backboardd")) {
   static uint64_t lastDumpUs[4];
   const uint64_t now=nowUs();
   if(now-lastDumpUs[i]>40000000ULL) {
    lastDumpUs[i]=now;
    char path[96];
    snprintf(path,sizeof path,"/var/local/display-%u-%zux%zu-%zu.raw",IOSurfaceGetID(surface),width,height,pitch);
    FILE *file=fopen(path,"wb");
    if(file) {
     const size_t bytes=pitch*height,wrote=fwrite(base,1,bytes,file);
     fclose(file);
     NBLOG(@"native-metal: display dump %s %zu/%zu bytes",path,wrote,bytes);
    }
   }
  }
 }
 row("T pipeline n=%llu total=%llums max=%llums",(unsigned long long)gTimePipeline.count.load(),ms(gTimePipeline.total.load()),ms(gTimePipeline.slowest.load()));
 row("T library n=%llu total=%llums max=%llums",(unsigned long long)gTimeLibrary.count.load(),ms(gTimeLibrary.total.load()),ms(gTimeLibrary.slowest.load()));
 row("T function n=%llu total=%llums max=%llums",
  (unsigned long long)gTimeFunction.count.load(),ms(gTimeFunction.total.load()),ms(gTimeFunction.slowest.load()));
 row("G commit-to-complete n=%llu total=%llums max=%llums mean=%lluus",(unsigned long long)gTimeEncodeToCommit.count.load(),ms(gTimeEncodeToCommit.total.load()),
  ms(gTimeEncodeToCommit.slowest.load()),(unsigned long long)(gTimeEncodeToCommit.count.load()?gTimeEncodeToCommit.total.load()/gTimeEncodeToCommit.count.load():0));
 row("J scheduled wait n=%llu total=%llums max=%llums",(unsigned long long)gTimeWaitScheduled.count.load(),ms(gTimeWaitScheduled.total.load()),ms(gTimeWaitScheduled.slowest.load()));
 row("J completed wait n=%llu total=%llums max=%llums",(unsigned long long)gTimeWaitCompleted.count.load(),ms(gTimeWaitCompleted.total.load()),ms(gTimeWaitCompleted.slowest.load()));
 row("J resource wait n=%llu total=%llums max=%llums",(unsigned long long)gTimeResourceWait.count.load(),ms(gTimeResourceWait.total.load()),ms(gTimeResourceWait.slowest.load()));
 row("J resource checks=%llu skipped=%llu",(unsigned long long)gResourceChecks.load(),(unsigned long long)gResourceSkipped.load());
 row("J surface cache n=%llu bytes=%llu dup=%llu us=%llu max=%llu",(unsigned long long)gTimeSurfaceFlush.count.load(),
  (unsigned long long)gSurfaceFlushBytes.load(),(unsigned long long)gSurfaceFlushDuplicates.load(),
  (unsigned long long)gTimeSurfaceFlush.total.load(),(unsigned long long)gTimeSurfaceFlush.slowest.load());
 // The runtime's VkPipeline makings (the creation log, METAL2VULKAN_LOG_PIPELINES; they happen at draws, not at the state's creation) and
 // its shader cache: where the driver's compile time goes.
 uint64_t work[10]={};
 if(gDevice && nmb_device_work_stats(gDevice,work)) {
  row("V vkpipe n=%llu total=%llums max=%llums waited=%llums failed=%llu",
   (unsigned long long)work[0],ms(work[1]),ms(work[2]),ms(work[3]),(unsigned long long)work[4]);
  row("V cache hit%llu miss%llu wr%llu | msg i%llu w%llu",(unsigned long long)work[7],(unsigned long long)work[8],(unsigned long long)work[9],(unsigned long long)work[5],
   (unsigned long long)work[6]);
  char warning[200];size_t n=nmb_last_warning(warning,sizeof warning);
  if(n){row("W %.86s",warning);if(n>86)row("Wb %.86s",warning+86);}
 }
 {
  std::lock_guard<std::mutex> lock(gProblemLock);
  char formats[160];native_bridge_metal_formats_locked(formats,sizeof formats);row("F %.86s",formats);
  row("P0 %.86s",gLastProblems[0]);row("P0b %.86s",strlen(gLastProblems[0])>86?gLastProblems[0]+86:"");
  row("P1 %.86s",gLastProblems[1]);row("P1b %.86s",strlen(gLastProblems[1])>86?gLastProblems[1]+86:"");
 }
 {
  std::lock_guard<std::mutex> lock(gCommitLock);
  const uint32_t newest=(uint32_t)gCommits.load();
  row("%s","Q timing v2: per-buffer API counts; ctc=commit-to-callback; age includes caller idle");
  for(uint32_t k=0;k<20 && k<newest;k++) {
   const CommitRecord &r=gCommitRing[(newest-k)%32];
   if(r.index!=newest-k)continue;
   uint64_t restores=0;
   if(r.index>1) {
    const CommitRecord &previous=gCommitRing[(r.index-1)%32];
    if(previous.index==r.index-1)restores=r.mapRestores-previous.mapRestores;
   }
   row("K%u t=%llu.%03llus rp%u dr%u kpx%llu cs%u bl%u mr%llu ctc=%lluus",r.index,(unsigned long long)(r.committedUs/1000000),(unsigned long long)((r.committedUs/1000)%1000),
    r.work.passes,r.work.draws,(unsigned long long)(r.work.pixels>>10),r.work.dispatches,r.work.blits,
    (unsigned long long)restores,(unsigned long long)r.callbackUs);
   if(k<4)row("E%u age=%lluus scheduled=%lldus",r.index,(unsigned long long)r.ageUs,(long long)r.scheduledUs);
  }
 }
 return at;
}

extern "C" size_t native_bridge_metal_formats(char *out,size_t size) {
 std::lock_guard<std::mutex> lock(gProblemLock);
 return native_bridge_metal_formats_locked(out,size);
}
