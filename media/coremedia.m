// The parts of CoreMedia that WebKit uses and Darling leaves empty. The objects are Darling's own: the structures
// below are those of its CMCore.c, and layoutIsKnown checks that before anything is touched.
#import "media.h"
#include <CoreFoundation/CFRuntime.h>
#include <CoreAudio/CoreAudioTypes.h>
#include <mach/mach_time.h>

typedef struct {
    CFMutableDictionaryRef propagating, local;
} Attachments;

struct OpaqueCMBlockBuffer {
    CFRuntimeBase base;
    void *memory;
    size_t blockLength;
    CFAllocatorRef blockAllocator;
    CMBlockBufferCustomBlockSource source;
    Boolean hasSource;
    size_t offset, dataLength;
    Attachments attachments;
};

struct opaqueCMSampleBuffer {
    CFRuntimeBase base;
    CMBlockBufferRef data;
    CVImageBufferRef image;
    CMFormatDescriptionRef format;
    CMItemCount count;
    CMSampleTimingInfo *timing;
    CMItemCount timings;
    size_t *sizes;
    CMItemCount sizeCount;
    CFMutableArrayRef attachments;
    Boolean ready;
    CMSampleBufferMakeDataReadyCallback makeReady;
    void *refcon;
    Attachments bearer;
};

FILE *SOWMediaTalk(void) {
    static FILE *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (access("/usr/local/lib/media-log", F_OK)) return;
        char p[64];
        snprintf(p, sizeof p, "/private/tmp/media-%d.log", getpid());
        f = fopen(p, "a");
    });
    return f;
}

static BOOL layoutIsKnown(void) {
    static BOOL ok;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char *m = malloc(64);
        CMBlockBufferRef b = NULL;
        CMSampleBufferRef s = NULL;
        size_t size = 40;
        CMSampleTimingInfo t = {CMTimeMake(1, 7), CMTimeMake(2, 7), CMTimeMake(3, 7)};
        CMBlockBufferCreateWithMemoryBlock(NULL, m, 64, kCFAllocatorMalloc, NULL, 24, 40, 0, &b);
        ok = b && b->memory == m && b->blockLength == 64 && b->blockAllocator == kCFAllocatorMalloc && !b->hasSource &&
             b->offset == 24 && b->dataLength == 40;
        if (ok) CMSampleBufferCreate(NULL, b, true, NULL, NULL, NULL, 1, 1, &t, 1, &size, &s);
        ok = ok && s && s->data == b && s->count == 1 && s->timings == 1 &&
             s->timing[0].presentationTimeStamp.value == 2 && s->sizeCount == 1 && s->sizes[0] == 40 && s->ready;
        if (!ok) fprintf(stderr, "[media] CoreMedia's objects have another layout than expected: no video\n");
        if (s) CFRelease(s);
        if (b) CFRelease(b);
    });
    return ok;
}

#pragma mark Block buffers: always one piece of memory, made larger when something is added

static BOOL ownsMemory(CMBlockBufferRef b) {
    return !b->hasSource && !b->offset && b->memory && b->blockAllocator == kCFAllocatorMalloc;
}

static OSStatus reserve(CMBlockBufferRef b, size_t size) {
    if (ownsMemory(b) && b->blockLength >= size) return 0;
    size_t room = MAX(size, ownsMemory(b) ? b->blockLength * 2 : size);
    void *m = malloc(MAX(room, 16));
    if (!m) return kCMBlockBufferBlockAllocationFailedErr;
    if (b->memory) {
        memcpy(m, (char *)b->memory + b->offset, b->dataLength);
        if (b->hasSource) {
            if (b->source.FreeBlock) b->source.FreeBlock(b->source.refCon, b->memory, b->blockLength);
        } else if (b->blockAllocator != kCFAllocatorNull) {
            CFAllocatorDeallocate(b->blockAllocator, b->memory);
        }
    }
    if (b->blockAllocator) CFRelease(b->blockAllocator);
    b->blockAllocator = CFRetain(kCFAllocatorMalloc);
    b->hasSource = false;
    b->offset = 0;
    b->memory = m;
    b->blockLength = MAX(room, 16);
    return 0;
}

static OSStatus append(CMBlockBufferRef b, const void *bytes, size_t length) {
    OSStatus e = reserve(b, b->dataLength + length);
    if (e) return e;
    memcpy((char *)b->memory + b->dataLength, bytes, length);
    b->dataLength += length;
    return 0;
}

GIVE(OSStatus, CMBlockBufferCreateEmpty,
     (CFAllocatorRef a, uint32_t capacity, CMBlockBufferFlags flags, CMBlockBufferRef *out)) {
    if (!out) return kCMBlockBufferBadPointerParameterErr;
    *out = NULL;
    if (!layoutIsKnown()) return kCMBlockBufferStructureAllocationFailedErr;
    return CMBlockBufferCreateWithMemoryBlock(a, malloc(16), 16, kCFAllocatorMalloc, NULL, 0, 0, 0, out);
}

GIVE(OSStatus, CMBlockBufferAppendBufferReference,
     (CMBlockBufferRef b, CMBlockBufferRef from, size_t offset, size_t length, CMBlockBufferFlags flags)) {
    if (!b || !from) return kCMBlockBufferBadPointerParameterErr;
    if (offset > from->dataLength || length > from->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    if (!length) length = from->dataLength - offset;
    if (!length) return 0;
    if (!from->memory) return kCMBlockBufferUnallocatedBlockErr;
    if (b == from) {
        OSStatus e = reserve(b, b->dataLength + length);
        if (e) return e;
    }
    return append(b, (char *)from->memory + from->offset + offset, length);
}

GIVE(OSStatus, CMBlockBufferAppendMemoryBlock,
     (CMBlockBufferRef b, void *m, size_t size, CFAllocatorRef a, const CMBlockBufferCustomBlockSource *source,
      size_t offset, size_t length, CMBlockBufferFlags flags)) {
    if (!b) return kCMBlockBufferBadPointerParameterErr;
    CMBlockBufferRef piece = NULL;
    OSStatus e = CMBlockBufferCreateWithMemoryBlock(NULL, m, size, a, source, offset, length,
                                                    flags | kCMBlockBufferAssureMemoryNowFlag, &piece);
    if (e) return e;
    e = sow_CMBlockBufferAppendBufferReference(b, piece, 0, 0, 0);
    CFRelease(piece);
    return e;
}

static void releaseParent(void *parent, void *m, size_t n) { CFRelease(parent); }

GIVE(OSStatus, CMBlockBufferCreateWithBufferReference,
     (CFAllocatorRef a, CMBlockBufferRef from, size_t offset, size_t length, CMBlockBufferFlags flags,
      CMBlockBufferRef *out)) {
    if (!from || !out) return kCMBlockBufferBadPointerParameterErr;
    *out = NULL;
    if (offset > from->dataLength || length > from->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    if (!length) length = from->dataLength - offset;
    if (!length) return sow_CMBlockBufferCreateEmpty(a, 0, 0, out);
    CMBlockBufferCustomBlockSource s = {0};
    s.FreeBlock = releaseParent;
    s.refCon = (void *)CFRetain(from);
    OSStatus e = CMBlockBufferCreateWithMemoryBlock(a, (char *)from->memory + from->offset + offset, length, NULL, &s,
                                                    0, length, 0, out);
    if (e) CFRelease(from);
    return e;
}

GIVE(OSStatus, CMBlockBufferCreateContiguous,
     (CFAllocatorRef a, CMBlockBufferRef from, CFAllocatorRef b, const CMBlockBufferCustomBlockSource *s, size_t offset,
      size_t length, CMBlockBufferFlags flags, CMBlockBufferRef *out)) {
    if (!(flags & kCMBlockBufferAlwaysCopyDataFlag))
        return sow_CMBlockBufferCreateWithBufferReference(a, from, offset, length, 0, out);
    OSStatus e = sow_CMBlockBufferCreateEmpty(a, 0, 0, out);
    return e ? e : sow_CMBlockBufferAppendBufferReference(*out, from, offset, length, 0);
}

GIVE(OSStatus, CMBlockBufferReplaceDataBytes, (const void *bytes, CMBlockBufferRef b, size_t offset, size_t length)) {
    if (!b || !bytes) return kCMBlockBufferBadPointerParameterErr;
    if (offset > b->dataLength || length > b->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    OSStatus e = CMBlockBufferAssureBlockMemory(b);
    if (e) return e;
    memcpy((char *)b->memory + b->offset + offset, bytes, length);
    return 0;
}

GIVE(OSStatus, CMBlockBufferAccessDataBytes,
     (CMBlockBufferRef b, size_t offset, size_t length, void *room, char **out)) {
    if (!b || !out) return kCMBlockBufferBadPointerParameterErr;
    if (offset > b->dataLength || length > b->dataLength - offset) return kCMBlockBufferBadLengthParameterErr;
    if (!b->memory) return kCMBlockBufferUnallocatedBlockErr;
    *out = (char *)b->memory + b->offset + offset;
    return 0;
}

#pragma mark Sample buffers

static CFStringRef const packetsKey = CFSTR("sow.packets"), outputTimeKey = CFSTR("sow.outputTime");

const AudioStreamPacketDescription *SOWPackets(CMSampleBufferRef s, CMItemCount *n) {
    CFDataRef d = s ? CMGetAttachment(s, packetsKey, NULL) : NULL;
    *n = d ? CFDataGetLength(d) / sizeof(AudioStreamPacketDescription) : 0;
    return d ? (const void *)CFDataGetBytePtr(d) : NULL;
}

static CMSampleTimingInfo timingOf(CMSampleBufferRef s, CMItemCount i) {
    CMSampleTimingInfo none = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
    if (!s->timings) return none;
    if (s->timings > 1) return s->timing[i];
    CMSampleTimingInfo t = s->timing[0];
    if (!i || !CMTIME_IS_NUMERIC(t.duration)) return t;
    CMTime step = CMTimeMultiply(t.duration, (int32_t)i);
    t.presentationTimeStamp = CMTimeAdd(t.presentationTimeStamp, step);
    if (CMTIME_IS_VALID(t.decodeTimeStamp)) t.decodeTimeStamp = CMTimeAdd(t.decodeTimeStamp, step);
    return t;
}

static size_t sizeOf(CMSampleBufferRef s, CMItemCount i) {
    return !s->sizeCount ? (s->count == 1 && s->data ? s->data->dataLength : 0) : s->sizes[s->sizeCount == 1 ? 0 : i];
}

GIVE(OSStatus, CMAudioSampleBufferCreateWithPacketDescriptions,
     (CFAllocatorRef a, CMBlockBufferRef data, Boolean ready, CMSampleBufferMakeDataReadyCallback make, void *refcon,
      CMFormatDescriptionRef format, CMItemCount count, CMTime time, const AudioStreamPacketDescription *packets,
      CMSampleBufferRef *out)) {
    if (!format || !out) return kCMSampleBufferError_RequiredParameterMissing;
    *out = NULL;
    if (!layoutIsKnown()) return kCMSampleBufferError_AllocationFailed;
    const AudioStreamBasicDescription *f = CMAudioFormatDescriptionGetStreamBasicDescription(format);
    if (!f || f->mSampleRate <= 0) return kCMSampleBufferError_InvalidMediaFormat;
    int32_t rate = (int32_t)f->mSampleRate;
    BOOL varies = NO;
    uint64_t end = 0;
    for (CMItemCount i = 0; packets && i < count; i++) {
        varies |= packets[i].mVariableFramesInPacket != 0;
        end = packets[i].mStartOffset + (uint64_t)packets[i].mDataByteSize;
        if (packets[i].mStartOffset < 0 || (data && end > data->dataLength))
            return kCMSampleBufferError_InvalidEntryCount;
    }
    CMSampleTimingInfo one = {CMTimeMake(MAX(f->mFramesPerPacket, 1), rate), time, kCMTimeInvalid}, *each = NULL;
    size_t fixed = f->mBytesPerPacket ?: f->mBytesPerFrame, *sizes = NULL;
    int64_t at = 0;
    if (packets && count) {
        sizes = malloc(count * sizeof *sizes);
        if (varies) each = malloc(count * sizeof *each);
        for (CMItemCount i = 0; i < count; i++) {
            sizes[i] = packets[i].mDataByteSize;
            if (!varies) continue;
            uint32_t frames = packets[i].mVariableFramesInPacket ?: f->mFramesPerPacket;
            each[i] =
                (CMSampleTimingInfo){CMTimeMake(frames, rate), CMTimeAdd(time, CMTimeMake(at, rate)), kCMTimeInvalid};
            at += frames;
        }
    }
    OSStatus e = CMSampleBufferCreate(a, data, ready, make, refcon, format, count, each ? count : 1, each ?: &one,
                                      sizes ? count : 1, sizes ?: &fixed, out);
    if (!e && sizes) {
        CFDataRef d = CFDataCreate(NULL, (const UInt8 *)packets, count * sizeof *packets);
        CMSetAttachment(*out, packetsKey, d, kCMAttachmentMode_ShouldNotPropagate);
        CFRelease(d);
    }
    free(sizes);
    free(each);
    return e;
}

GIVE(OSStatus, CMAudioSampleBufferCreateReadyWithPacketDescriptions,
     (CFAllocatorRef a, CMBlockBufferRef data, CMFormatDescriptionRef format, CMItemCount count, CMTime time,
      const AudioStreamPacketDescription *packets, CMSampleBufferRef *out)) {
    return sow_CMAudioSampleBufferCreateWithPacketDescriptions(a, data, true, NULL, NULL, format, count, time, packets,
                                                               out);
}

GIVE(OSStatus, CMSampleBufferGetAudioStreamPacketDescriptions,
     (CMSampleBufferRef s, size_t room, AudioStreamPacketDescription *out, size_t *needed)) {
    CMItemCount n;
    const AudioStreamPacketDescription *p = SOWPackets(s, &n);
    if (needed) *needed = n * sizeof *p;
    if (!out) return 0;
    if (room < n * sizeof *p) return kCMSampleBufferError_ArrayTooSmall;
    if (n) memcpy(out, p, n * sizeof *p);
    return 0;
}

GIVE(OSStatus, CMSampleBufferGetAudioStreamPacketDescriptionsPtr,
     (CMSampleBufferRef s, const AudioStreamPacketDescription **out, size_t *size)) {
    CMItemCount n;
    const AudioStreamPacketDescription *p = SOWPackets(s, &n);
    if (out) *out = p;
    if (size) *size = n * sizeof *p;
    return 0;
}

// A run of samples with the parent's data, sample attachments and other attachments. Its data is shared, not copied.
static OSStatus copyRange(CFAllocatorRef a, CMSampleBufferRef s, CMItemCount first, CMItemCount count,
                          CMItemCount timings, const CMSampleTimingInfo *timing, CMSampleBufferRef *out) {
    if (!s || !out) return kCMSampleBufferError_RequiredParameterMissing;
    *out = NULL;
    if (first < 0 || count < 0 || first > s->count || count > s->count - first)
        return kCMSampleBufferError_SampleIndexOutOfRange;
    BOOL whole = !first && count == s->count;
    size_t from = 0, length = 0;
    OSStatus e = 0;
    CMBlockBufferRef data = NULL;
    if (!whole && s->count > 1 && !s->sizeCount) return kCMSampleBufferError_BufferHasNoSampleSizes;
    for (CMItemCount i = 0; !whole && i < first + count; i++) {
        if (i < first)
            from += sizeOf(s, i);
        else
            length += sizeOf(s, i);
    }
    if (s->data) {
        if (whole)
            data = (void *)CFRetain(s->data);
        else if ((e = sow_CMBlockBufferCreateWithBufferReference(NULL, s->data, from, length, 0, &data)))
            return e;
    }
    CMSampleTimingInfo *t = NULL;
    CMItemCount n = timings;
    if (!timing && s->timings) {
        n = s->timings == 1 ? 1 : count;
        t = malloc(MAX(n, 1) * sizeof *t);
        for (CMItemCount i = 0; i < n; i++)
            t[i] = timingOf(s, first + i);
        timing = t;
    }
    CMItemCount sizes = s->sizeCount > 1 ? count : s->sizeCount;
    e = s->image ? CMSampleBufferCreateForImageBuffer(a, s->image, true, NULL, NULL, s->format, timing, out)
                 : CMSampleBufferCreate(a, data, s->ready, s->makeReady, s->refcon, s->format, count, n, timing, sizes,
                                        sizes ? s->sizes + (s->sizeCount > 1 ? first : 0) : NULL, out);
    if (!e) {
        CMItemCount all;
        const AudioStreamPacketDescription *p = SOWPackets(s, &all);
        CFDictionaryRef d;
        for (int mode = 0; mode < 2; mode++) {
            if ((d = CMCopyDictionaryOfAttachments(NULL, s, mode))) {
                CMSetAttachments(*out, d, mode);
                CFRelease(d);
            }
        }
        if (p && !whole && first + count <= all) {
            NSMutableData *cut = [NSMutableData dataWithBytes:p + first length:count * sizeof *p];
            AudioStreamPacketDescription *q = cut.mutableBytes;
            for (CMItemCount i = 0; i < count; i++)
                q[i].mStartOffset -= from;
            CMSetAttachment(*out, packetsKey, (CFDataRef)cut, kCMAttachmentMode_ShouldNotPropagate);
        }
        if (s->attachments) {
            CFArrayRef to = CMSampleBufferGetSampleAttachmentsArray(*out, true);
            for (CMItemCount i = 0; i < count && first + i < CFArrayGetCount(s->attachments) && i < CFArrayGetCount(to);
                 i++) {
                [(NSMutableDictionary *)CFArrayGetValueAtIndex(to, i)
                    addEntriesFromDictionary:(id)CFArrayGetValueAtIndex(s->attachments, first + i)];
            }
        }
    }
    if (data) CFRelease(data);
    free(t);
    return e;
}

GIVE(OSStatus, CMSampleBufferCreateCopy, (CFAllocatorRef a, CMSampleBufferRef s, CMSampleBufferRef *out)) {
    return copyRange(a, s, 0, s ? s->count : 0, 0, NULL, out);
}

GIVE(OSStatus, CMSampleBufferCreateCopyWithNewTiming,
     (CFAllocatorRef a, CMSampleBufferRef s, CMItemCount n, const CMSampleTimingInfo *t, CMSampleBufferRef *out)) {
    OSStatus e = copyRange(a, s, 0, s ? s->count : 0, n, t, out);
    if (!e) CMRemoveAttachment(*out, outputTimeKey);
    return e;
}

GIVE(OSStatus, CMSampleBufferCopySampleBufferForRange,
     (CFAllocatorRef a, CMSampleBufferRef s, CFRange r, CMSampleBufferRef *out)) {
    return copyRange(a, s, r.location, r.length, 0, NULL, out);
}

GIVE(OSStatus, CMSampleBufferCallBlockForEachSample,
     (CMSampleBufferRef s, OSStatus (^block)(CMSampleBufferRef, CMItemCount))) {
    if (!s || !block) return kCMSampleBufferError_RequiredParameterMissing;
    if (s->count == 1) return block(s, 0);
    OSStatus e = 0;
    for (CMItemCount i = 0; !e && i < s->count; i++) {
        CMSampleBufferRef one;
        if ((e = copyRange(NULL, s, i, 1, 0, NULL, &one))) break;
        e = block(one, i);
        CFRelease(one);
    }
    return e;
}

GIVE(OSStatus, CMSampleBufferGetSampleTimingInfo, (CMSampleBufferRef s, CMItemIndex i, CMSampleTimingInfo *out)) {
    if (!s || !out) return kCMSampleBufferError_RequiredParameterMissing;
    if (i < 0 || i >= s->count) return kCMSampleBufferError_SampleIndexOutOfRange;
    if (!s->timings) return kCMSampleBufferError_BufferHasNoSampleTimingInfo;
    *out = timingOf(s, i);
    return 0;
}

GIVE(OSStatus, CMSampleBufferGetSampleTimingInfoArray,
     (CMSampleBufferRef s, CMItemCount room, CMSampleTimingInfo *out, CMItemCount *needed)) {
    if (!s) return kCMSampleBufferError_RequiredParameterMissing;
    if (needed) *needed = s->timings;
    if (!s->timings) return kCMSampleBufferError_BufferHasNoSampleTimingInfo;
    if (!out) return 0;
    if (room < s->timings) return kCMSampleBufferError_ArrayTooSmall;
    memcpy(out, s->timing, s->timings * sizeof *out);
    return 0;
}

GIVE(OSStatus, CMSampleBufferGetSampleSizeArray,
     (CMSampleBufferRef s, CMItemCount room, size_t *out, CMItemCount *needed)) {
    if (!s) return kCMSampleBufferError_RequiredParameterMissing;
    if (needed) *needed = s->sizeCount;
    if (!s->sizeCount) return kCMSampleBufferError_BufferHasNoSampleSizes;
    if (!out) return 0;
    if (room < s->sizeCount) return kCMSampleBufferError_ArrayTooSmall;
    memcpy(out, s->sizes, s->sizeCount * sizeof *out);
    return 0;
}

GIVE(size_t, CMSampleBufferGetSampleSize, (CMSampleBufferRef s, CMItemIndex i)) {
    return s && i >= 0 && i < s->count ? sizeOf(s, i) : 0;
}

GIVE(size_t, CMSampleBufferGetTotalSampleSize, (CMSampleBufferRef s)) {
    if (!s) return 0;
    if (s->sizeCount == 1) return s->sizes[0] * s->count;
    size_t n = 0;
    for (CMItemCount i = 0; i < s->count; i++)
        n += sizeOf(s, i);
    return n;
}

GIVE(OSStatus, CMSampleBufferSetDataBuffer, (CMSampleBufferRef s, CMBlockBufferRef data)) {
    if (!s || !data) return kCMSampleBufferError_RequiredParameterMissing;
    if (s->data) return kCMSampleBufferError_AlreadyHasDataBuffer;
    s->data = (void *)CFRetain(data);
    return 0;
}

GIVE(OSStatus, CMSampleBufferSetDataReady, (CMSampleBufferRef s)) {
    if (!s) return kCMSampleBufferError_RequiredParameterMissing;
    s->ready = true;
    return 0;
}

CMTime SOWTimeOf(CMSampleBufferRef s) {
    CFDictionaryRef d = CMGetAttachment(s, outputTimeKey, NULL);
    return d ? CMTimeMakeFromDictionary(d) : CMSampleBufferGetPresentationTimeStamp(s);
}

GIVE(CMTime, CMSampleBufferGetOutputPresentationTimeStamp, (CMSampleBufferRef s)) {
    return s ? SOWTimeOf(s) : kCMTimeInvalid;
}

GIVE(CMTime, CMSampleBufferGetOutputDuration, (CMSampleBufferRef s)) { return CMSampleBufferGetDuration(s); }

GIVE(OSStatus, CMSampleBufferSetOutputPresentationTimeStamp, (CMSampleBufferRef s, CMTime t)) {
    if (!s) return kCMSampleBufferError_RequiredParameterMissing;
    if (!CMTIME_IS_VALID(t)) {
        CMRemoveAttachment(s, outputTimeKey);
        return 0;
    }
    CFDictionaryRef d = CMTimeCopyAsDictionary(t, NULL);
    CMSetAttachment(s, outputTimeKey, d, kCMAttachmentMode_ShouldNotPropagate);
    CFRelease(d);
    return 0;
}

// Sound that is not interleaved lies channel after channel in the data.
GIVE(OSStatus, CMSampleBufferSetDataBufferFromAudioBufferList,
     (CMSampleBufferRef s, CFAllocatorRef a, CFAllocatorRef b, uint32_t flags, const AudioBufferList *list)) {
    if (!s || !list) return kCMSampleBufferError_RequiredParameterMissing;
    if (s->data) return kCMSampleBufferError_AlreadyHasDataBuffer;
    CMBlockBufferRef data;
    OSStatus e = sow_CMBlockBufferCreateEmpty(a, 0, 0, &data);
    for (UInt32 i = 0; !e && i < list->mNumberBuffers; i++)
        e = append(data, list->mBuffers[i].mData, list->mBuffers[i].mDataByteSize);
    if (e) {
        if (data) CFRelease(data);
        return e;
    }
    s->data = data;
    s->ready = true;
    return 0;
}

GIVE(OSStatus, CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer,
     (CMSampleBufferRef s, size_t *needed, AudioBufferList *list, size_t room, CFAllocatorRef a, CFAllocatorRef b,
      uint32_t flags, CMBlockBufferRef *out)) {
    if (out) *out = NULL;
    const AudioStreamBasicDescription *f = s ? CMAudioFormatDescriptionGetStreamBasicDescription(s->format) : NULL;
    if (!f || !s->data || !s->data->memory) return kCMSampleBufferError_RequiredParameterMissing;
    UInt32 n = f->mFormatID == kAudioFormatLinearPCM && f->mFormatFlags & kAudioFormatFlagIsNonInterleaved
                   ? f->mChannelsPerFrame
                   : 1;
    size_t size = offsetof(AudioBufferList, mBuffers) + n * sizeof(AudioBuffer);
    if (needed) *needed = size;
    if (!list) return 0;
    if (room < size) return kCMSampleBufferError_ArrayTooSmall;
    char *p = (char *)s->data->memory + s->data->offset;
    size_t each = s->data->dataLength / n;
    list->mNumberBuffers = n;
    for (UInt32 i = 0; i < n; i++)
        list->mBuffers[i] = (AudioBuffer){n > 1 ? 1 : f->mChannelsPerFrame, (UInt32)each, p + i * each};
    if (out) *out = (void *)CFRetain(s->data);
    return 0;
}

NAMED(kCMSampleAttachmentKey_DoNotDisplay)
NAMED(kCMSampleBufferAttachmentKey_DisplayEmptyMediaImmediately)
NAMED(kCMSampleBufferAttachmentKey_DrainAfterDecoding)
NAMED(kCMSampleBufferAttachmentKey_EmptyMedia)
NAMED(kCMSampleBufferAttachmentKey_EndsPreviousSampleDuration)
NAMED(kCMSampleBufferAttachmentKey_PostNotificationWhenConsumed)
NAMED(kCMFormatDescriptionExtension_ContainsAlphaChannel)
NAMED(kCMFormatDescriptionExtension_AlphaChannelMode)
NAMED(kCMFormatDescriptionAlphaChannelMode_PremultipliedAlpha)
NAMED(kCMFormatDescriptionAlphaChannelMode_StraightAlpha)

// Called by compat/softlink.m for each name that a program looks up at run time.
extern struct sowEntry tableStart __asm__("section$start$__DATA$__sowtable"), tableEnd
    __asm__("section$end$__DATA$__sowtable");

__attribute__((visibility("default"))) const void *SOWMediaSymbol(const char *name) {
    static CFMutableDictionaryRef byName;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        byName = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, NULL);
        for (struct sowEntry *e = &tableStart; e < &tableEnd; e++)
            CFDictionarySetValue(byName, (CFStringRef) @(e->name), e->address);
    });
    CFStringRef key = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    const void *r = CFDictionaryGetValue(byName, key);
    CFRelease(key);
    return r;
}
