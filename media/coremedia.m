// The parts of CoreMedia that WebKit uses and Darling leaves empty. The objects are Darling's own: the structures below are those of its
// CMCore.c, and layoutIsKnown checks that before anything is touched.
#import "media.h"
#include <CoreFoundation/CFRuntime.h>
#include <CoreAudio/CoreAudioTypes.h>
#include <mach/mach_time.h>

typedef struct { CFMutableDictionaryRef propagating, local; } Attachments;
struct OpaqueCMBlockBuffer {
    CFRuntimeBase base; void *memory; size_t blockLength; CFAllocatorRef blockAllocator; CMBlockBufferCustomBlockSource source; Boolean hasSource;
    size_t offset, dataLength; Attachments attachments;
};
struct opaqueCMSampleBuffer {
    CFRuntimeBase base; CMBlockBufferRef data; CVImageBufferRef image; CMFormatDescriptionRef format; CMItemCount count; CMSampleTimingInfo *timing; CMItemCount timings;
    size_t *sizes; CMItemCount sizeCount; CFMutableArrayRef attachments; Boolean ready; CMSampleBufferMakeDataReadyCallback makeReady; void *refcon; Attachments bearer;
};
FILE *SOWMediaTalk(void) {
    static FILE *f; static dispatch_once_t once; dispatch_once(&once, ^{ if (access("/usr/local/lib/media-log", F_OK)) return; char p[64]; snprintf(p, sizeof p, "/private/tmp/media-%d.log", getpid()); f = fopen(p, "a"); }); return f;
}

static BOOL layoutIsKnown(void) {
    static BOOL ok; static dispatch_once_t once;
    dispatch_once(&once, ^{
        char *m = malloc(64); CMBlockBufferRef b = NULL; CMSampleBufferRef s = NULL; size_t size = 40;
        CMSampleTimingInfo t = { CMTimeMake(1, 7), CMTimeMake(2, 7), CMTimeMake(3, 7) };
        CMBlockBufferCreateWithMemoryBlock(NULL, m, 64, kCFAllocatorMalloc, NULL, 24, 40, 0, &b);
        ok = b && b->memory == m && b->blockLength == 64 && b->blockAllocator == kCFAllocatorMalloc && !b->hasSource && b->offset == 24 && b->dataLength == 40;
        if (ok) CMSampleBufferCreate(NULL, b, true, NULL, NULL, NULL, 1, 1, &t, 1, &size, &s);
        ok = ok && s && s->data == b && s->count == 1 && s->timings == 1 && s->timing[0].presentationTimeStamp.value == 2 && s->sizeCount == 1 && s->sizes[0] == 40 && s->ready;
        if (!ok) fprintf(stderr, "[media] CoreMedia's objects have another layout than expected: no video\n");
        if (s) CFRelease(s); if (b) CFRelease(b);
    });
    return ok;
}

#pragma mark Block buffers: always one piece of memory, made larger when something is added

static BOOL ownsMemory(CMBlockBufferRef b) { return !b->hasSource && !b->offset && b->memory && b->blockAllocator == kCFAllocatorMalloc; }
static OSStatus reserve(CMBlockBufferRef b, size_t size) {
    if (ownsMemory(b) && b->blockLength >= size) return 0;
    size_t room = MAX(size, ownsMemory(b) ? b->blockLength * 2 : size); void *m = malloc(MAX(room, 16)); if (!m) return kCMBlockBufferBlockAllocationFailedErr;
    if (b->memory) {
        memcpy(m, (char *)b->memory + b->offset, b->dataLength);
        if (b->hasSource) { if (b->source.FreeBlock) b->source.FreeBlock(b->source.refCon, b->memory, b->blockLength); }
        else if (b->blockAllocator != kCFAllocatorNull) CFAllocatorDeallocate(b->blockAllocator, b->memory);
    }
    if (b->blockAllocator) CFRelease(b->blockAllocator);
    b->blockAllocator = CFRetain(kCFAllocatorMalloc); b->hasSource = false; b->offset = 0; b->memory = m; b->blockLength = MAX(room, 16);
    return 0;
}
static OSStatus append(CMBlockBufferRef b, const void *bytes, size_t length) {
    OSStatus e = reserve(b, b->dataLength + length); if (e) return e;
    memcpy((char *)b->memory + b->dataLength, bytes, length); b->dataLength += length; return 0;
}
GIVE(OSStatus, CMBlockBufferCreateEmpty, (CFAllocatorRef a, uint32_t capacity, CMBlockBufferFlags flags, CMBlockBufferRef *out)) {
    if (!out) return kCMBlockBufferBadPointerParameterErr; *out = NULL; if (!layoutIsKnown()) return kCMBlockBufferStructureAllocationFailedErr;
    return CMBlockBufferCreateWithMemoryBlock(a, malloc(16), 16, kCFAllocatorMalloc, NULL, 0, 0, 0, out);
}
GIVE(OSStatus, CMBlockBufferAppendBufferReference, (CMBlockBufferRef b, CMBlockBufferRef from, size_t offset, size_t length, CMBlockBufferFlags flags)) {
    if (!b || !from) return kCMBlockBufferBadPointerParameterErr;
    if (offset > from->dataLength || length > from->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    if (!length) length = from->dataLength - offset; if (!length) return 0;
    if (!from->memory) return kCMBlockBufferUnallocatedBlockErr;
    if (b == from) { OSStatus e = reserve(b, b->dataLength + length); if (e) return e; }
    return append(b, (char *)from->memory + from->offset + offset, length);
}
GIVE(OSStatus, CMBlockBufferAppendMemoryBlock, (CMBlockBufferRef b, void *m, size_t size, CFAllocatorRef a, const CMBlockBufferCustomBlockSource *source, size_t offset, size_t length, CMBlockBufferFlags flags)) {
    if (!b) return kCMBlockBufferBadPointerParameterErr; CMBlockBufferRef piece = NULL;
    OSStatus e = CMBlockBufferCreateWithMemoryBlock(NULL, m, size, a, source, offset, length, flags | kCMBlockBufferAssureMemoryNowFlag, &piece); if (e) return e;
    e = sow_CMBlockBufferAppendBufferReference(b, piece, 0, 0, 0); CFRelease(piece); return e;
}
static void releaseParent(void *parent, void *m, size_t n) { CFRelease(parent); }
GIVE(OSStatus, CMBlockBufferCreateWithBufferReference, (CFAllocatorRef a, CMBlockBufferRef from, size_t offset, size_t length, CMBlockBufferFlags flags, CMBlockBufferRef *out)) {
    if (!from || !out) return kCMBlockBufferBadPointerParameterErr; *out = NULL;
    if (offset > from->dataLength || length > from->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    if (!length) length = from->dataLength - offset; if (!length) return sow_CMBlockBufferCreateEmpty(a, 0, 0, out);
    CMBlockBufferCustomBlockSource s = { 0 }; s.FreeBlock = releaseParent; s.refCon = (void *)CFRetain(from);
    OSStatus e = CMBlockBufferCreateWithMemoryBlock(a, (char *)from->memory + from->offset + offset, length, NULL, &s, 0, length, 0, out); if (e) CFRelease(from); return e;
}
GIVE(OSStatus, CMBlockBufferCreateContiguous, (CFAllocatorRef a, CMBlockBufferRef from, CFAllocatorRef b, const CMBlockBufferCustomBlockSource *s, size_t offset, size_t length, CMBlockBufferFlags flags, CMBlockBufferRef *out)) {
    if (!(flags & kCMBlockBufferAlwaysCopyDataFlag)) return sow_CMBlockBufferCreateWithBufferReference(a, from, offset, length, 0, out);
    OSStatus e = sow_CMBlockBufferCreateEmpty(a, 0, 0, out); return e ? e : sow_CMBlockBufferAppendBufferReference(*out, from, offset, length, 0);
}
GIVE(OSStatus, CMBlockBufferReplaceDataBytes, (const void *bytes, CMBlockBufferRef b, size_t offset, size_t length)) {
    if (!b || !bytes) return kCMBlockBufferBadPointerParameterErr;
    if (offset > b->dataLength || length > b->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    OSStatus e = CMBlockBufferAssureBlockMemory(b); if (e) return e; memcpy((char *)b->memory + b->offset + offset, bytes, length); return 0;
}
GIVE(OSStatus, CMBlockBufferAccessDataBytes, (CMBlockBufferRef b, size_t offset, size_t length, void *room, char **out)) {
    if (!b || !out) return kCMBlockBufferBadPointerParameterErr; if (offset > b->dataLength || length > b->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    if (!b->memory) return kCMBlockBufferUnallocatedBlockErr; *out = (char *)b->memory + b->offset + offset; return 0;
}

#pragma mark Sample buffers

static CFStringRef const packetsKey = CFSTR("sow.packets"), outputTimeKey = CFSTR("sow.outputTime");
const AudioStreamPacketDescription *SOWPackets(CMSampleBufferRef s, CMItemCount *n) {
    CFDataRef d = s ? CMGetAttachment(s, packetsKey, NULL) : NULL; *n = d ? CFDataGetLength(d) / sizeof(AudioStreamPacketDescription) : 0; return d ? (const void *)CFDataGetBytePtr(d) : NULL;
}
static CMSampleTimingInfo timingOf(CMSampleBufferRef s, CMItemCount i) {
    CMSampleTimingInfo none = { kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid }; if (!s->timings) return none; if (s->timings > 1) return s->timing[i];
    CMSampleTimingInfo t = s->timing[0]; if (!i || !CMTIME_IS_NUMERIC(t.duration)) return t;
    CMTime step = CMTimeMultiply(t.duration, (int32_t)i); t.presentationTimeStamp = CMTimeAdd(t.presentationTimeStamp, step);
    if (CMTIME_IS_VALID(t.decodeTimeStamp)) t.decodeTimeStamp = CMTimeAdd(t.decodeTimeStamp, step); return t;
}
static size_t sizeOf(CMSampleBufferRef s, CMItemCount i) { return !s->sizeCount ? (s->count == 1 && s->data ? s->data->dataLength : 0) : s->sizes[s->sizeCount == 1 ? 0 : i]; }

GIVE(OSStatus, CMAudioSampleBufferCreateWithPacketDescriptions, (CFAllocatorRef a, CMBlockBufferRef data, Boolean ready, CMSampleBufferMakeDataReadyCallback make, void *refcon, CMFormatDescriptionRef format,
    CMItemCount count, CMTime time, const AudioStreamPacketDescription *packets, CMSampleBufferRef *out)) {
    if (!format || !out) return kCMSampleBufferError_RequiredParameterMissing; *out = NULL; if (!layoutIsKnown()) return kCMSampleBufferError_AllocationFailed;
    const AudioStreamBasicDescription *f = CMAudioFormatDescriptionGetStreamBasicDescription(format); if (!f || f->mSampleRate <= 0) return kCMSampleBufferError_InvalidMediaFormat;
    int32_t rate = (int32_t)f->mSampleRate; BOOL varies = NO; uint64_t end = 0;
    for (CMItemCount i = 0; packets && i < count; i++) {
        varies |= packets[i].mVariableFramesInPacket != 0; end = packets[i].mStartOffset + (uint64_t)packets[i].mDataByteSize;
        if (packets[i].mStartOffset < 0 || (data && end > data->dataLength)) return kCMSampleBufferError_InvalidEntryCount;
    }
    CMSampleTimingInfo one = { CMTimeMake(MAX(f->mFramesPerPacket, 1), rate), time, kCMTimeInvalid }, *each = NULL; size_t fixed = f->mBytesPerPacket ?: f->mBytesPerFrame, *sizes = NULL; int64_t at = 0;
    if (packets && count) {
        sizes = malloc(count * sizeof *sizes); if (varies) each = malloc(count * sizeof *each);
        for (CMItemCount i = 0; i < count; i++) {
            sizes[i] = packets[i].mDataByteSize; if (!varies) continue;
            uint32_t frames = packets[i].mVariableFramesInPacket ?: f->mFramesPerPacket; each[i] = (CMSampleTimingInfo) { CMTimeMake(frames, rate), CMTimeAdd(time, CMTimeMake(at, rate)), kCMTimeInvalid }; at += frames;
        }
    }
    OSStatus e = CMSampleBufferCreate(a, data, ready, make, refcon, format, count, each ? count : 1, each ?: &one, sizes ? count : 1, sizes ?: &fixed, out);
    if (!e && sizes) { CFDataRef d = CFDataCreate(NULL, (const UInt8 *)packets, count * sizeof *packets); CMSetAttachment(*out, packetsKey, d, kCMAttachmentMode_ShouldNotPropagate); CFRelease(d); }
    free(sizes); free(each); return e;
}
GIVE(OSStatus, CMAudioSampleBufferCreateReadyWithPacketDescriptions, (CFAllocatorRef a, CMBlockBufferRef data, CMFormatDescriptionRef format, CMItemCount count, CMTime time, const AudioStreamPacketDescription *packets, CMSampleBufferRef *out)) {
    return sow_CMAudioSampleBufferCreateWithPacketDescriptions(a, data, true, NULL, NULL, format, count, time, packets, out);
}
GIVE(OSStatus, CMSampleBufferGetAudioStreamPacketDescriptions, (CMSampleBufferRef s, size_t room, AudioStreamPacketDescription *out, size_t *needed)) {
    CMItemCount n; const AudioStreamPacketDescription *p = SOWPackets(s, &n); if (needed) *needed = n * sizeof *p; if (!out) return 0;
    if (room < n * sizeof *p) return kCMSampleBufferError_ArrayTooSmall; if (n) memcpy(out, p, n * sizeof *p); return 0;
}
GIVE(OSStatus, CMSampleBufferGetAudioStreamPacketDescriptionsPtr, (CMSampleBufferRef s, const AudioStreamPacketDescription **out, size_t *size)) {
    CMItemCount n; const AudioStreamPacketDescription *p = SOWPackets(s, &n); if (out) *out = p; if (size) *size = n * sizeof *p; return 0;
}
// A run of samples with the parent's data, sample attachments and other attachments. Its data is shared, not copied.
static OSStatus copyRange(CFAllocatorRef a, CMSampleBufferRef s, CMItemCount first, CMItemCount count, CMItemCount timings, const CMSampleTimingInfo *timing, CMSampleBufferRef *out) {
    if (!s || !out) return kCMSampleBufferError_RequiredParameterMissing; *out = NULL;
    if (first < 0 || count < 0 || first > s->count || count > s->count - first) return kCMSampleBufferError_SampleIndexOutOfRange;
    BOOL whole = !first && count == s->count; size_t from = 0, length = 0; OSStatus e = 0; CMBlockBufferRef data = NULL;
    if (!whole && s->count > 1 && !s->sizeCount) return kCMSampleBufferError_BufferHasNoSampleSizes;
    for (CMItemCount i = 0; !whole && i < first + count; i++) if (i < first) from += sizeOf(s, i); else length += sizeOf(s, i);
    if (s->data) { if (whole) data = (void *)CFRetain(s->data); else if ((e = sow_CMBlockBufferCreateWithBufferReference(NULL, s->data, from, length, 0, &data))) return e; }
    CMSampleTimingInfo *t = NULL; CMItemCount n = timings;
    if (!timing && s->timings) { n = s->timings == 1 ? 1 : count; t = malloc(MAX(n, 1) * sizeof *t); for (CMItemCount i = 0; i < n; i++) t[i] = timingOf(s, first + i); timing = t; }
    CMItemCount sizes = s->sizeCount > 1 ? count : s->sizeCount;
    e = s->image ? CMSampleBufferCreateForImageBuffer(a, s->image, true, NULL, NULL, s->format, timing, out)
                 : CMSampleBufferCreate(a, data, s->ready, s->makeReady, s->refcon, s->format, count, n, timing, sizes, sizes ? s->sizes + (s->sizeCount > 1 ? first : 0) : NULL, out);
    if (!e) {
        CMItemCount all; const AudioStreamPacketDescription *p = SOWPackets(s, &all); CFDictionaryRef d;
        for (int mode = 0; mode < 2; mode++) if ((d = CMCopyDictionaryOfAttachments(NULL, s, mode))) { CMSetAttachments(*out, d, mode); CFRelease(d); }
        if (p && !whole && first + count <= all) {
            NSMutableData *cut = [NSMutableData dataWithBytes:p + first length:count * sizeof *p]; AudioStreamPacketDescription *q = cut.mutableBytes; for (CMItemCount i = 0; i < count; i++) q[i].mStartOffset -= from;
            CMSetAttachment(*out, packetsKey, (CFDataRef)cut, kCMAttachmentMode_ShouldNotPropagate);
        }
        if (s->attachments) {
            CFArrayRef to = CMSampleBufferGetSampleAttachmentsArray(*out, true);
            for (CMItemCount i = 0; i < count && first + i < CFArrayGetCount(s->attachments) && i < CFArrayGetCount(to); i++)
                [(NSMutableDictionary *)CFArrayGetValueAtIndex(to, i) addEntriesFromDictionary:(id)CFArrayGetValueAtIndex(s->attachments, first + i)];
        }
    }
    if (data) CFRelease(data); free(t); return e;
}
GIVE(OSStatus, CMSampleBufferCreateCopy, (CFAllocatorRef a, CMSampleBufferRef s, CMSampleBufferRef *out)) { return copyRange(a, s, 0, s ? s->count : 0, 0, NULL, out); }
GIVE(OSStatus, CMSampleBufferCreateCopyWithNewTiming, (CFAllocatorRef a, CMSampleBufferRef s, CMItemCount n, const CMSampleTimingInfo *t, CMSampleBufferRef *out)) {
    OSStatus e = copyRange(a, s, 0, s ? s->count : 0, n, t, out); if (!e) CMRemoveAttachment(*out, outputTimeKey); return e;
}
GIVE(OSStatus, CMSampleBufferCopySampleBufferForRange, (CFAllocatorRef a, CMSampleBufferRef s, CFRange r, CMSampleBufferRef *out)) { return copyRange(a, s, r.location, r.length, 0, NULL, out); }
GIVE(OSStatus, CMSampleBufferCallBlockForEachSample, (CMSampleBufferRef s, OSStatus (^block)(CMSampleBufferRef, CMItemCount))) {
    if (!s || !block) return kCMSampleBufferError_RequiredParameterMissing; if (s->count == 1) return block(s, 0);
    OSStatus e = 0; for (CMItemCount i = 0; !e && i < s->count; i++) { CMSampleBufferRef one; if ((e = copyRange(NULL, s, i, 1, 0, NULL, &one))) break; e = block(one, i); CFRelease(one); } return e;
}
GIVE(OSStatus, CMSampleBufferGetSampleTimingInfo, (CMSampleBufferRef s, CMItemIndex i, CMSampleTimingInfo *out)) {
    if (!s || !out) return kCMSampleBufferError_RequiredParameterMissing; if (i < 0 || i >= s->count) return kCMSampleBufferError_SampleIndexOutOfRange;
    if (!s->timings) return kCMSampleBufferError_BufferHasNoSampleTimingInfo; *out = timingOf(s, i); return 0;
}
GIVE(OSStatus, CMSampleBufferGetSampleTimingInfoArray, (CMSampleBufferRef s, CMItemCount room, CMSampleTimingInfo *out, CMItemCount *needed)) {
    if (!s) return kCMSampleBufferError_RequiredParameterMissing; if (needed) *needed = s->timings; if (!s->timings) return kCMSampleBufferError_BufferHasNoSampleTimingInfo;
    if (!out) return 0; if (room < s->timings) return kCMSampleBufferError_ArrayTooSmall; memcpy(out, s->timing, s->timings * sizeof *out); return 0;
}
GIVE(OSStatus, CMSampleBufferGetSampleSizeArray, (CMSampleBufferRef s, CMItemCount room, size_t *out, CMItemCount *needed)) {
    if (!s) return kCMSampleBufferError_RequiredParameterMissing; if (needed) *needed = s->sizeCount; if (!s->sizeCount) return kCMSampleBufferError_BufferHasNoSampleSizes;
    if (!out) return 0; if (room < s->sizeCount) return kCMSampleBufferError_ArrayTooSmall; memcpy(out, s->sizes, s->sizeCount * sizeof *out); return 0;
}
GIVE(size_t, CMSampleBufferGetSampleSize, (CMSampleBufferRef s, CMItemIndex i)) { return s && i >= 0 && i < s->count ? sizeOf(s, i) : 0; }
GIVE(size_t, CMSampleBufferGetTotalSampleSize, (CMSampleBufferRef s)) {
    if (!s) return 0; if (s->sizeCount == 1) return s->sizes[0] * s->count; size_t n = 0; for (CMItemCount i = 0; i < s->count; i++) n += sizeOf(s, i); return n;
}
GIVE(OSStatus, CMSampleBufferSetDataBuffer, (CMSampleBufferRef s, CMBlockBufferRef data)) {
    if (!s || !data) return kCMSampleBufferError_RequiredParameterMissing; if (s->data) return kCMSampleBufferError_AlreadyHasDataBuffer; s->data = (void *)CFRetain(data); return 0;
}
GIVE(OSStatus, CMSampleBufferSetDataReady, (CMSampleBufferRef s)) { if (!s) return kCMSampleBufferError_RequiredParameterMissing; s->ready = true; return 0; }
CMTime SOWTimeOf(CMSampleBufferRef s) {
    CFDictionaryRef d = CMGetAttachment(s, outputTimeKey, NULL); return d ? CMTimeMakeFromDictionary(d) : CMSampleBufferGetPresentationTimeStamp(s);
}
GIVE(CMTime, CMSampleBufferGetOutputPresentationTimeStamp, (CMSampleBufferRef s)) { return s ? SOWTimeOf(s) : kCMTimeInvalid; }
GIVE(CMTime, CMSampleBufferGetOutputDuration, (CMSampleBufferRef s)) { return CMSampleBufferGetDuration(s); }
GIVE(OSStatus, CMSampleBufferSetOutputPresentationTimeStamp, (CMSampleBufferRef s, CMTime t)) {
    if (!s) return kCMSampleBufferError_RequiredParameterMissing; if (!CMTIME_IS_VALID(t)) { CMRemoveAttachment(s, outputTimeKey); return 0; }
    CFDictionaryRef d = CMTimeCopyAsDictionary(t, NULL); CMSetAttachment(s, outputTimeKey, d, kCMAttachmentMode_ShouldNotPropagate); CFRelease(d); return 0;
}
// Sound that is not interleaved lies channel after channel in the data.
GIVE(OSStatus, CMSampleBufferSetDataBufferFromAudioBufferList, (CMSampleBufferRef s, CFAllocatorRef a, CFAllocatorRef b, uint32_t flags, const AudioBufferList *list)) {
    if (!s || !list) return kCMSampleBufferError_RequiredParameterMissing; if (s->data) return kCMSampleBufferError_AlreadyHasDataBuffer; CMBlockBufferRef data; OSStatus e = sow_CMBlockBufferCreateEmpty(a, 0, 0, &data);
    for (UInt32 i = 0; !e && i < list->mNumberBuffers; i++) e = append(data, list->mBuffers[i].mData, list->mBuffers[i].mDataByteSize);
    if (e) { if (data) CFRelease(data); return e; } s->data = data; s->ready = true; return 0;
}
GIVE(OSStatus, CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer, (CMSampleBufferRef s, size_t *needed, AudioBufferList *list, size_t room, CFAllocatorRef a, CFAllocatorRef b, uint32_t flags, CMBlockBufferRef *out)) {
    if (out) *out = NULL; const AudioStreamBasicDescription *f = s ? CMAudioFormatDescriptionGetStreamBasicDescription(s->format) : NULL; if (!f || !s->data || !s->data->memory) return kCMSampleBufferError_RequiredParameterMissing;
    UInt32 n = f->mFormatID == kAudioFormatLinearPCM && f->mFormatFlags & kAudioFormatFlagIsNonInterleaved ? f->mChannelsPerFrame : 1; size_t size = offsetof(AudioBufferList, mBuffers) + n * sizeof(AudioBuffer);
    if (needed) *needed = size; if (!list) return 0; if (room < size) return kCMSampleBufferError_ArrayTooSmall;
    char *p = (char *)s->data->memory + s->data->offset; size_t each = s->data->dataLength / n; list->mNumberBuffers = n;
    for (UInt32 i = 0; i < n; i++) list->mBuffers[i] = (AudioBuffer) { n > 1 ? 1 : f->mChannelsPerFrame, (UInt32)each, p + i * each };
    if (out) *out = (void *)CFRetain(s->data); return 0;
}

#pragma mark Formats

GIVE(CGSize, CMVideoFormatDescriptionGetPresentationDimensions, (CMVideoFormatDescriptionRef f, Boolean pixelShape, Boolean cleanAperture)) {
    CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(f); double w = d.width, h = d.height;
    NSDictionary *a = cleanAperture ? (id)CMFormatDescriptionGetExtension(f, kCVImageBufferCleanApertureKey) : nil, *r = pixelShape ? (id)CMFormatDescriptionGetExtension(f, kCVImageBufferPixelAspectRatioKey) : nil;
    if (a) { double x = [a[@"Width"] doubleValue], y = [a[@"Height"] doubleValue]; if (x > 0 && y > 0) w = x, h = y; }
    if (r) { double x = [r[@"HorizontalSpacing"] doubleValue], y = [r[@"VerticalSpacing"] doubleValue]; if (x > 0 && y > 0) w = w * x / y; }
    return CGSizeMake(w, h);
}
// The best format in a description is its only one here. The list items live as long as the process: there are few formats.
GIVE(const SOWFormatItem *, CMAudioFormatDescriptionGetRichestDecodableFormat, (CMAudioFormatDescriptionRef f)) {
    static struct known { SOWFormatItem item; struct known *next; } *all; static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    const AudioStreamBasicDescription *d = CMAudioFormatDescriptionGetStreamBasicDescription(f); if (!d) return NULL;
    size_t n; const AudioChannelLayout *l = CMAudioFormatDescriptionGetChannelLayout(f, &n); AudioChannelLayoutTag tag = l ? l->mChannelLayoutTag : d->mChannelsPerFrame == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;
    pthread_mutex_lock(&lock); struct known *k = all; while (k && (memcmp(&k->item.mASBD, d, sizeof *d) || k->item.mChannelLayoutTag != tag)) k = k->next;
    if (!k) { k = calloc(1, sizeof *k); k->item.mASBD = *d; k->item.mChannelLayoutTag = tag; k->next = all; all = k; }
    pthread_mutex_unlock(&lock); return &k->item;
}
GIVE(const SOWFormatItem *, CMAudioFormatDescriptionGetMostCompatibleFormat, (CMAudioFormatDescriptionRef f)) { return sow_CMAudioFormatDescriptionGetRichestDecodableFormat(f); }
GIVE(const SOWFormatItem *, CMAudioFormatDescriptionGetFormatList, (CMAudioFormatDescriptionRef f, size_t *size)) { const SOWFormatItem *i = sow_CMAudioFormatDescriptionGetRichestDecodableFormat(f); if (size) *size = i ? sizeof *i : 0; return i; }

// Reads the bits of an H.264 parameter set, without the bytes put in to keep start codes unique.
struct bits { const uint8_t *p; size_t size, at; int zeros, bit; };
static unsigned bit(struct bits *b) {
    if (!b->bit) { if (b->at < b->size && b->zeros >= 2 && b->p[b->at] == 3) b->at++, b->zeros = 0; if (b->at < b->size) b->zeros = b->p[b->at] ? 0 : b->zeros + 1; }
    unsigned v = b->at < b->size ? b->p[b->at] >> (7 - b->bit) & 1 : 0; if (++b->bit == 8) b->bit = 0, b->at++; return v;
}
static unsigned some(struct bits *b, int n) { unsigned v = 0; while (n--) v = v << 1 | bit(b); return v; }
static unsigned golomb(struct bits *b) { int n = 0; while (n < 32 && b->at < b->size && !bit(b)) n++; return n ? (1u << n) - 1 + some(b, n) : 0; }
static int signedGolomb(struct bits *b) { unsigned v = golomb(b); return v & 1 ? (int)(v / 2 + 1) : -(int)(v / 2); }
// What a stream says of its colours, in the words Apple's descriptions have for them. Without it a small picture in BT.709, as WebKit sends them, is taken for BT.601.
static void coloursFrom(struct bits *b, NSMutableDictionary *d) {
    if (bit(b) && some(b, 8) == 255) some(b, 32); if (bit(b)) bit(b); if (!bit(b)) return; some(b, 3); if (bit(b)) d[(id)kCMFormatDescriptionExtension_FullRangeVideo] = @YES; if (!bit(b)) return;
    int primaries = some(b, 8), transfer = some(b, 8), matrix = some(b, 8); if (b->at >= b->size) return;
    id p = primaries == 1 ? (id)kCVImageBufferColorPrimaries_ITU_R_709_2 : primaries == 5 ? (id)kCVImageBufferColorPrimaries_EBU_3213 : primaries == 6 || primaries == 7 ? (id)kCVImageBufferColorPrimaries_SMPTE_C : primaries == 9 ? (id)kCVImageBufferColorPrimaries_ITU_R_2020 : nil;
    id t = transfer == 1 || transfer == 6 || transfer == 14 || transfer == 15 ? (id)kCVImageBufferTransferFunction_ITU_R_709_2 : transfer == 13 ? @"IEC_sRGB" : transfer == 16 ? @"SMPTE_ST_2084_PQ" : transfer == 18 ? @"ITU_R_2100_HLG" : nil;
    id m = matrix == 1 ? (id)kCVImageBufferYCbCrMatrix_ITU_R_709_2 : matrix == 5 || matrix == 6 ? (id)kCVImageBufferYCbCrMatrix_ITU_R_601_4 : matrix == 9 ? (id)kCVImageBufferYCbCrMatrix_ITU_R_2020 : nil;
    if (p) d[(id)kCVImageBufferColorPrimariesKey] = p; if (t) d[(id)kCVImageBufferTransferFunctionKey] = t; if (m) d[(id)kCVImageBufferYCbCrMatrixKey] = m;
}
static NSData *plain(const uint8_t *p, size_t n) { NSMutableData *d = [NSMutableData dataWithCapacity:n]; int zeros = 0; for (size_t i = 0; i < n; i++) { if (zeros >= 2 && p[i] == 3) { zeros = 0; continue; } zeros = p[i] ? 0 : zeros + 1; [d appendBytes:p + i length:1]; } return d; }
static BOOL sizeFromSPS(const uint8_t *p, size_t n, int *width, int *height, NSMutableDictionary *more) {
    NSData *whole = plain(p, n); struct bits b = { whole.bytes, whole.length, 1 }; int profile = some(&b, 8), chroma = 1, separate = 0; some(&b, 16); golomb(&b);
    if (profile == 100 || profile == 110 || profile == 122 || profile == 244 || profile == 44 || profile == 83 || profile == 86 || profile == 118 || profile == 128) {
        chroma = golomb(&b); if (chroma == 3) separate = bit(&b); golomb(&b); golomb(&b); bit(&b);
        if (bit(&b)) for (int i = 0; i < (chroma == 3 ? 12 : 8); i++) if (bit(&b)) { int last = 8, next = 8; for (int j = 0; j < (i < 6 ? 16 : 64); j++) { if (next) next = (last + signedGolomb(&b) + 256) % 256; if (next) last = next; } }
    }
    golomb(&b); unsigned order = golomb(&b); if (!order) golomb(&b); else if (order == 1) { bit(&b); signedGolomb(&b); signedGolomb(&b); for (unsigned i = golomb(&b); i-- && b.at < b.size;) signedGolomb(&b); }
    golomb(&b); bit(&b); int w = (golomb(&b) + 1) * 16, h = golomb(&b) + 1, frames = bit(&b); if (!frames) bit(&b); h *= 16 * (2 - frames); bit(&b);
    if (bit(&b)) { int l = golomb(&b), r = golomb(&b), t = golomb(&b), m = golomb(&b), x = chroma && !separate && chroma < 3 ? 2 : 1, y = (chroma == 1 && !separate ? 2 : 1) * (2 - frames); w -= (l + r) * x; h -= (t + m) * y; }
    *width = w; *height = h; if (b.at < b.size && bit(&b)) coloursFrom(&b, more); return b.at <= b.size && w > 0 && h > 0 && w <= 16384 && h <= 16384;
}
GIVE(OSStatus, CMVideoFormatDescriptionCreateFromH264ParameterSets, (CFAllocatorRef a, size_t count, const uint8_t *const *sets, const size_t *sizes, int lengthSize, CMFormatDescriptionRef *out)) {
    if (!out) return kCMFormatDescriptionError_InvalidParameter; *out = NULL; NSMutableData *c = [NSMutableData data]; NSMutableDictionary *more = [NSMutableDictionary dictionary]; int w = 0, h = 0;
    for (int kind = 7; kind <= 8; kind++) {
        uint8_t n = 0; for (size_t i = 0; i < count; i++) n += sizes[i] > 3 && (sets[i][0] & 31) == kind; if (!n) return kCMFormatDescriptionError_InvalidParameter;
        if (kind == 7) for (size_t i = 0; i < count; i++) if (sizes[i] > 3 && (sets[i][0] & 31) == 7) { uint8_t head[5] = { 1, sets[i][1], sets[i][2], sets[i][3], 0xfc | (lengthSize - 1) }; [c appendBytes:head length:5]; if (!sizeFromSPS(sets[i], sizes[i], &w, &h, more)) return kCMFormatDescriptionError_InvalidParameter; break; }
        uint8_t number = kind == 7 ? 0xe0 | n : n; [c appendBytes:&number length:1];
        for (size_t i = 0; i < count; i++) if (sizes[i] > 3 && (sets[i][0] & 31) == kind) { uint8_t l[2] = { sizes[i] >> 8, sizes[i] }; [c appendBytes:l length:2]; [c appendBytes:sets[i] length:sizes[i]]; }
    }
    more[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{ @"avcC": c }; return CMVideoFormatDescriptionCreate(a, kCMVideoCodecType_H264, w, h, (CFDictionaryRef)more, out);
}
// HEVC's sequence parameter set holds the colours behind its sets of reference pictures, each of which may be told as a change of another.
static BOOL hevcFromSPS(const uint8_t *p, size_t n, int *width, int *height, int *kinds, NSMutableDictionary *more) {
    NSData *whole = plain(p, n); struct bits s = { whole.bytes, whole.length, 2 }, *b = &s; some(b, 4); int layers = some(b, 3), has[8] = { 0 }; some(b, 1); for (int i = 0; i < 12; i++) some(b, 8);
    for (int i = 0; i < layers; i++) has[i] = some(b, 2); if (layers) for (int i = layers; i < 8; i++) some(b, 2); for (int i = 0; i < layers; i++) { if (has[i] & 2) for (int j = 0; j < 11; j++) some(b, 8); if (has[i] & 1) some(b, 8); }
    golomb(b); int chroma = golomb(b); if (chroma == 3) bit(b); int w = golomb(b), h = golomb(b); if (bit(b)) { int x = chroma == 1 || chroma == 2 ? 2 : 1, y = chroma == 1 ? 2 : 1, l = golomb(b), r = golomb(b), t = golomb(b), m = golomb(b); w -= (l + r) * x; h -= (t + m) * y; }
    kinds[0] = chroma; kinds[1] = golomb(b); kinds[2] = golomb(b); *width = w; *height = h; if (s.at >= s.size || w <= 0 || h <= 0 || w > 16384 || h > 16384 || chroma > 3 || kinds[1] > 8 || kinds[2] > 8) return NO;
    int order = golomb(b) + 4; for (int i = bit(b) ? 0 : layers; i <= layers; i++) golomb(b), golomb(b), golomb(b); for (int i = 0; i < 6; i++) golomb(b);
    if (bit(b) && bit(b)) for (int size = 0; size < 4; size++) for (int m = 0; m < 6; m += size == 3 ? 3 : 1) { if (!bit(b)) golomb(b); else { if (size > 1) signedGolomb(b); for (int i = 0; i < MIN(64, 16 << (size * 2)); i++) signedGolomb(b); } }
    some(b, 2); if (bit(b)) some(b, 8), golomb(b), golomb(b), bit(b); unsigned sets = golomb(b), had[65] = { 0 }; if (sets > 64) return YES;
    for (unsigned i = 0; i < sets; i++) {
        if (i && bit(b)) { bit(b); golomb(b); for (unsigned j = 0, before = had[i - 1]; j <= before; j++) { BOOL used = bit(b); if (used || bit(b)) had[i]++; } }
        else { unsigned x = golomb(b), y = golomb(b); had[i] = x + y; if (had[i] > 16) return YES; for (unsigned j = 0; j < had[i]; j++) golomb(b), bit(b); }
    }
    if (bit(b)) { unsigned longs = golomb(b); if (longs > 32) return YES; for (unsigned i = 0; i < longs; i++) some(b, order), bit(b); } some(b, 2); if (s.at < s.size && bit(b)) coloursFrom(b, more); return YES;
}
extern NSData *SOWParameterRecord(int codec, NSArray<NSData *> *sets);       // compat/encoding.m
GIVE(OSStatus, CMVideoFormatDescriptionCreateFromHEVCParameterSets, (CFAllocatorRef a, size_t count, const uint8_t *const *p, const size_t *n, int length, CFDictionaryRef given, CMFormatDescriptionRef *out)) {
    if (!out || !p || !n) return kCMFormatDescriptionError_InvalidParameter; *out = NULL; NSMutableArray *sets = [NSMutableArray array]; NSMutableDictionary *more = [NSMutableDictionary dictionary]; int w = 0, h = 0, kinds[3];
    for (size_t i = 0; i < count; i++) { if (n[i] < 3) return kCMFormatDescriptionError_InvalidParameter; [sets addObject:[NSData dataWithBytes:p[i] length:n[i]]]; if ((p[i][0] >> 1 & 63) == 33 && !w && !hevcFromSPS(p[i], n[i], &w, &h, kinds, more)) return kCMFormatDescriptionError_InvalidParameter; }
    NSMutableData *r = [[SOWParameterRecord(2, sets) mutableCopy] autorelease]; if (!r || !w) return kCMFormatDescriptionError_InvalidParameter; uint8_t *c = r.mutableBytes; c[16] = 0xfc | kinds[0]; c[17] = 0xf8 | kinds[1]; c[18] = 0xf8 | kinds[2]; c[21] = (c[21] & 0xfc) | (length - 1);
    if (kinds[1]) more[@"BitsPerComponent"] = @(8 + kinds[1]); if (given) [more addEntriesFromDictionary:(id)given]; more[(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{ @"hvcC": r }; return CMVideoFormatDescriptionCreate(a, kCMVideoCodecType_HEVC, w, h, (CFDictionaryRef)more, out);
}

#pragma mark Timebases

CFStringRef const SOWRateChanged = CFSTR("kCMTimebaseNotification_EffectiveRateChanged"); TABLE(kCMTimebaseNotification_EffectiveRateChanged, &SOWRateChanged)
static CFStringRef const timeJumped = CFSTR("kCMTimebaseNotification_TimeJumped"); TABLE(kCMTimebaseNotification_TimeJumped, &timeJumped)
static struct timer { CMTimebaseRef base; dispatch_source_t source; CMTime when; struct timer *next; } *timers;
static pthread_mutex_t timerLock = PTHREAD_MUTEX_INITIALIZER;
// With the lock held. A timer of a clock that stands still, or without a time, waits forever.
static void arm(struct timer *t) {
    double rate = CMTimebaseGetRate(t->base), wait = (seconds(t->when) - seconds(CMTimebaseGetTime(t->base))) / rate;
    BOOL go = CMTIME_IS_NUMERIC(t->when) && rate != 0 && !isnan(wait) && wait < 1e6;
    dispatch_source_set_timer(t->source, go ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(wait, 0) * 1e9)) : DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 500000);
}
static void changed(CMTimebaseRef b, BOOL rate, BOOL time) {
    pthread_mutex_lock(&timerLock); for (struct timer *t = timers; t; t = t->next) if (t->base == b) arm(t); pthread_mutex_unlock(&timerLock);
    if (rate) CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(), SOWRateChanged, b, NULL, true);
    if (time) CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(), timeJumped, b, NULL, true);
}
void SOWSetTimebase(CMTimebaseRef b, double rate, CMTime time, CMTime host) {
    double before = CMTimebaseGetRate(b); CMTime now = CMClockGetTime(CMClockGetHostTimeClock()); BOOL jump = CMTIME_IS_NUMERIC(time);
    CMTimebaseSetRateAndAnchorTime(b, rate, jump ? time : CMTimebaseGetTime(b), CMTIME_IS_NUMERIC(host) ? host : now); changed(b, before != rate, jump);
}
GIVE(OSStatus, CMTimebaseSetRate, (CMTimebaseRef b, Float64 rate)) { double before = CMTimebaseGetRate(b); OSStatus e = CMTimebaseSetRate(b, rate); if (!e) changed(b, before != rate, NO); return e; }
GIVE(OSStatus, CMTimebaseSetTime, (CMTimebaseRef b, CMTime t)) { OSStatus e = CMTimebaseSetTime(b, t); if (!e) changed(b, NO, YES); return e; }
GIVE(OSStatus, CMTimebaseSetAnchorTime, (CMTimebaseRef b, CMTime t, CMTime m)) { OSStatus e = CMTimebaseSetAnchorTime(b, t, m); if (!e) changed(b, NO, YES); return e; }
GIVE(OSStatus, CMTimebaseSetRateAndAnchorTime, (CMTimebaseRef b, Float64 rate, CMTime t, CMTime m)) { double before = CMTimebaseGetRate(b); OSStatus e = CMTimebaseSetRateAndAnchorTime(b, rate, t, m); if (!e) changed(b, before != rate, YES); return e; }
GIVE(OSStatus, CMTimebaseAddTimerDispatchSource, (CMTimebaseRef b, dispatch_source_t s)) {
    if (!b || !s) return kCMTimebaseError_MissingRequiredParameter; struct timer *t = calloc(1, sizeof *t); t->base = (void *)CFRetain(b); t->source = s; dispatch_retain(s); t->when = kCMTimeInvalid;
    pthread_mutex_lock(&timerLock); t->next = timers; timers = t; arm(t); pthread_mutex_unlock(&timerLock); return 0;
}
GIVE(OSStatus, CMTimebaseRemoveTimerDispatchSource, (CMTimebaseRef b, dispatch_source_t s)) {
    struct timer *found = NULL; pthread_mutex_lock(&timerLock);
    for (struct timer **t = &timers; *t; t = &(*t)->next) if ((*t)->base == b && (*t)->source == s) { found = *t; *t = found->next; break; }
    pthread_mutex_unlock(&timerLock); if (!found) return kCMTimebaseError_InvalidParameter;
    dispatch_source_set_timer(s, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0); dispatch_release(found->source); CFRelease(found->base); free(found); return 0;
}
GIVE(OSStatus, CMTimebaseSetTimerDispatchSourceNextFireTime, (CMTimebaseRef b, dispatch_source_t s, CMTime when, uint32_t flags)) {
    OSStatus e = kCMTimebaseError_InvalidParameter; pthread_mutex_lock(&timerLock);
    for (struct timer *t = timers; t; t = t->next) if (t->base == b && t->source == s) { t->when = when; arm(t); e = 0; }
    pthread_mutex_unlock(&timerLock); return e;
}
GIVE(OSStatus, CMTimebaseSetTimerDispatchSourceToFireImmediately, (CMTimebaseRef b, dispatch_source_t s)) { dispatch_source_set_timer(s, DISPATCH_TIME_NOW, DISPATCH_TIME_FOREVER, 0); return 0; }
// Darling has one clock, the host's; sound is played along it.
GIVE(OSStatus, CMAudioClockCreate, (CFAllocatorRef a, CMClockRef *out)) { *out = (void *)CFRetain(CMClockGetHostTimeClock()); return 0; }
GIVE(OSStatus, CMAudioDeviceClockCreate, (CFAllocatorRef a, CFStringRef device, CMClockRef *out)) { *out = (void *)CFRetain(CMClockGetHostTimeClock()); return 0; }

#pragma mark Queues of buffers, as an Objective-C object: CFRetain and CFRelease work on those

@interface SOWBufferQueue : NSObject { @public CMBufferCallbacks calls; NSMutableArray *items, *triggers; BOOL ended; pthread_mutex_t lock; } @end
@interface SOWTrigger : NSObject { @public CMBufferQueueTriggerCallback call; void *refcon; CMBufferQueueTriggerCondition condition; CMTime time; CMItemCount count; BOOL was; } @end
@implementation SOWTrigger @end
@implementation SOWBufferQueue
- (instancetype)init { if ((self = [super init])) { items = [NSMutableArray new]; triggers = [NSMutableArray new]; pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&lock, &a); } return self; }
- (void)dealloc { [items release]; [triggers release]; pthread_mutex_destroy(&lock); [super dealloc]; }
- (CMTime)duration { CMTime t = kCMTimeZero; if (calls.getDuration) for (id b in items) t = CMTimeAdd(t, calls.getDuration((CMBufferRef)b, calls.refcon)); return t; }
- (CMTime)timeOf:(id)b { return b && calls.getPresentationTimeStamp ? calls.getPresentationTimeStamp((CMBufferRef)b, calls.refcon) : kCMTimeInvalid; }
- (BOOL)holds:(SOWTrigger *)t {
    int32_t c; CMItemCount n = items.count;
    switch (t->condition) {
        case 1: /* WhenDurationBecomesLessThan */ return CMTimeCompare(self.duration, t->time) < 0;
        case 2: /* WhenDurationBecomesLessThanOrEqualTo */ return CMTimeCompare(self.duration, t->time) <= 0;
        case 3: /* WhenDurationBecomesGreaterThan */ return CMTimeCompare(self.duration, t->time) > 0;
        case 4: /* WhenDurationBecomesGreaterThanOrEqualTo */ return CMTimeCompare(self.duration, t->time) >= 0;
        case 8: /* WhenEndOfDataReached */ return ended && !n;
        case 7: /* WhenDataBecomesReady */ return n && (!calls.isDataReady || calls.isDataReady((CMBufferRef)items[0], calls.refcon));
        case 10: /* WhenBufferCountBecomesLessThan */ return n < t->count;
        case 11: /* WhenBufferCountBecomesGreaterThan */ return n > t->count;
        default: return NO;
    }
}
- (void)look { for (SOWTrigger *t in [[triggers copy] autorelease]) { BOOL now = [self holds:t]; if (now && !t->was && t->call) { t->was = now; t->call(t->refcon, (CMBufferQueueTriggerToken)t); } t->was = now; } }
@end
#define LOCKED(q, ...) ({ SOWBufferQueue *Q = (id)(q); pthread_mutex_lock(&Q->lock); typeof(({ __VA_ARGS__; })) r = ({ __VA_ARGS__; }); pthread_mutex_unlock(&Q->lock); r; })
GIVE(OSStatus, CMBufferQueueCreate, (CFAllocatorRef a, CMItemCount capacity, const CMBufferCallbacks *c, CMBufferQueueRef *out)) { SOWBufferQueue *q = [SOWBufferQueue new]; q->calls = *c; *out = (CMBufferQueueRef)q; return 0; }
GIVE(OSStatus, CMBufferQueueEnqueue, (CMBufferQueueRef q, CMBufferRef b)) { return LOCKED(q, OSStatus e = 0; if (Q->ended) e = -12763; else { [Q->items addObject:(id)b]; [Q look]; } e); }
GIVE(CMBufferRef, CMBufferQueueDequeueAndRetain, (CMBufferQueueRef q)) { return LOCKED(q, id b = nil; if (Q->items.count) { b = [Q->items[0] retain]; [Q->items removeObjectAtIndex:0]; [Q look]; } (CMBufferRef)b); }
GIVE(CMBufferRef, CMBufferQueueGetHead, (CMBufferQueueRef q)) { return LOCKED(q, (CMBufferRef)[Q->items firstObject]); }
GIVE(Boolean, CMBufferQueueIsEmpty, (CMBufferQueueRef q)) { return q ? LOCKED(q, !Q->items.count) : true; }
GIVE(CMItemCount, CMBufferQueueGetBufferCount, (CMBufferQueueRef q)) { return q ? LOCKED(q, (CMItemCount)Q->items.count) : 0; }
GIVE(CMTime, CMBufferQueueGetDuration, (CMBufferQueueRef q)) { return LOCKED(q, [Q duration]); }
GIVE(CMTime, CMBufferQueueGetFirstPresentationTimeStamp, (CMBufferQueueRef q)) { return LOCKED(q, [Q timeOf:[Q->items firstObject]]); }
GIVE(CMTime, CMBufferQueueGetMaxPresentationTimeStamp, (CMBufferQueueRef q)) { return LOCKED(q, CMTime t = kCMTimeInvalid; for (id b in Q->items) { CMTime u = [Q timeOf:b]; t = CMTIME_IS_VALID(t) ? CMTimeMaximum(t, u) : u; } t); }
GIVE(CMTime, CMBufferQueueGetEndPresentationTimeStamp, (CMBufferQueueRef q)) { return LOCKED(q, CMTime t = kCMTimeInvalid; for (id b in Q->items) { CMTime u = CMTimeAdd([Q timeOf:b], Q->calls.getDuration((CMBufferRef)b, Q->calls.refcon)); t = CMTIME_IS_VALID(t) ? CMTimeMaximum(t, u) : u; } t); }
GIVE(OSStatus, CMBufferQueueMarkEndOfData, (CMBufferQueueRef q)) { return LOCKED(q, Q->ended = YES; [Q look]; (OSStatus)0); }
GIVE(Boolean, CMBufferQueueContainsEndOfData, (CMBufferQueueRef q)) { return LOCKED(q, Q->ended); }
GIVE(Boolean, CMBufferQueueIsAtEndOfData, (CMBufferQueueRef q)) { return LOCKED(q, (Boolean)(Q->ended && !Q->items.count)); }
GIVE(OSStatus, CMBufferQueueReset, (CMBufferQueueRef q)) { return LOCKED(q, [Q->items removeAllObjects]; Q->ended = NO; [Q look]; (OSStatus)0); }
GIVE(OSStatus, CMBufferQueueCallForEachBuffer, (CMBufferQueueRef q, OSStatus (*call)(CMBufferRef, void *), void *refcon)) { NSArray *all = LOCKED(q, [[Q->items copy] autorelease]); for (id b in all) { OSStatus e = call((CMBufferRef)b, refcon); if (e) return e; } return 0; }
static OSStatus addTrigger(CMBufferQueueRef q, CMBufferQueueTriggerCallback call, void *refcon, CMBufferQueueTriggerCondition condition, CMTime time, CMItemCount count, CMBufferQueueTriggerToken *out) {
    SOWTrigger *t = [[SOWTrigger new] autorelease]; t->call = call; t->refcon = refcon; t->condition = condition; t->time = time; t->count = count;
    return LOCKED(q, t->was = [Q holds:t]; [Q->triggers addObject:t]; if (out) *out = (CMBufferQueueTriggerToken)t; (OSStatus)0);
}
GIVE(OSStatus, CMBufferQueueInstallTrigger, (CMBufferQueueRef q, CMBufferQueueTriggerCallback call, void *refcon, CMBufferQueueTriggerCondition condition, CMTime time, CMBufferQueueTriggerToken *out)) { return addTrigger(q, call, refcon, condition, time, 0, out); }
GIVE(OSStatus, CMBufferQueueInstallTriggerWithIntegerThreshold, (CMBufferQueueRef q, CMBufferQueueTriggerCallback call, void *refcon, CMBufferQueueTriggerCondition condition, CMItemCount n, CMBufferQueueTriggerToken *out)) { return addTrigger(q, call, refcon, condition, kCMTimeInvalid, n, out); }
GIVE(OSStatus, CMBufferQueueRemoveTrigger, (CMBufferQueueRef q, CMBufferQueueTriggerToken t)) { return LOCKED(q, [Q->triggers removeObjectIdenticalTo:(id)t]; (OSStatus)0); }
static CMTime bufferDecodeTime(CMBufferRef b, void *r) { return CMSampleBufferGetDecodeTimeStamp((CMSampleBufferRef)b); }
static CMTime bufferTime(CMBufferRef b, void *r) { return SOWTimeOf((CMSampleBufferRef)b); }
static CMTime bufferDuration(CMBufferRef b, void *r) { return CMSampleBufferGetDuration((CMSampleBufferRef)b); }
static Boolean bufferReady(CMBufferRef b, void *r) { return CMSampleBufferDataIsReady((CMSampleBufferRef)b); }
static const CMBufferCallbacks sampleCalls = { .getDecodeTimeStamp = bufferDecodeTime, .getPresentationTimeStamp = bufferTime, .getDuration = bufferDuration, .isDataReady = bufferReady };
GIVE(const CMBufferCallbacks *, CMBufferQueueGetCallbacksForUnsortedSampleBuffers, (void)) { return &sampleCalls; }
GIVE(const CMBufferCallbacks *, CMBufferQueueGetCallbacksForSampleBuffersSortedByOutputPTS, (void)) { return &sampleCalls; }

NAMED(kCMSampleAttachmentKey_DoNotDisplay) NAMED(kCMSampleBufferAttachmentKey_DisplayEmptyMediaImmediately) NAMED(kCMSampleBufferAttachmentKey_DrainAfterDecoding)
NAMED(kCMSampleBufferAttachmentKey_EmptyMedia) NAMED(kCMSampleBufferAttachmentKey_EndsPreviousSampleDuration) NAMED(kCMSampleBufferAttachmentKey_PostNotificationWhenConsumed)
NAMED(kCMFormatDescriptionExtension_ContainsAlphaChannel) NAMED(kCMFormatDescriptionExtension_AlphaChannelMode) NAMED(kCMFormatDescriptionAlphaChannelMode_PremultipliedAlpha) NAMED(kCMFormatDescriptionAlphaChannelMode_StraightAlpha)

// Called by compat/softlink.m for each name that a program looks up at run time.
extern struct sowEntry tableStart __asm__("section$start$__DATA$__sowtable"), tableEnd __asm__("section$end$__DATA$__sowtable");
__attribute__((visibility("default"))) const void *SOWMediaSymbol(const char *name) {
    static CFMutableDictionaryRef byName; static dispatch_once_t once;
    dispatch_once(&once, ^{ byName = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, NULL); for (struct sowEntry *e = &tableStart; e < &tableEnd; e++) CFDictionarySetValue(byName, (CFStringRef)@(e->name), e->address); });
    CFStringRef key = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8); const void *r = CFDictionaryGetValue(byName, key); CFRelease(key); return r;
}
