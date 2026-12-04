// Shared-memory contract between the Moonlight Studio writer (Dart FFI) and
// the DirectShow camera filter.
//
// Both sides must use these exact offsets, sizes and field order. Change the
// version whenever the layout changes; the filter refuses to read a mapping
// whose version it does not understand, and the writer refuses to attach to a
// mapping it did not create.
//
// Layout: one named section containing a header followed by three frame slots.
// The writer always writes into the next slot in round-robin order and bumps
// that slot's sequence twice (odd while writing, even when complete). The
// reader copies a slot whose sequence is even and unchanged across the copy,
// and prefers the highest sequence, so a torn frame is never shown.

#ifndef MOONLIGHT_VCAM_SHARED_H
#define MOONLIGHT_VCAM_SHARED_H

#include <cstdint>

namespace moonlight_vcam {

// Session-local so two users on the same machine cannot read each other's
// camera. The filter runs in the consuming app's session, which is the same
// session as the Studio app.
constexpr wchar_t kMappingName[] = L"Local\\MoonlightStudioCamera";

constexpr uint32_t kMagic = 0x43564C4D;  // 'MLVC'
constexpr uint32_t kVersion = 1;
constexpr uint32_t kSlotCount = 3;

// Frames larger than this are rejected rather than silently cropped.
constexpr uint32_t kMaxWidth = 1920;
constexpr uint32_t kMaxHeight = 1080;
constexpr uint32_t kSlotStride = kMaxWidth * 4;
constexpr uint32_t kSlotBytes = kSlotStride * kMaxHeight;

constexpr uint32_t kFormatBgra = 0;
constexpr wchar_t kMagicKey[] = L"MoonlightStudioCamera";

#pragma pack(push, 8)

struct Slot {
  // Even: complete frame. Odd: the writer is mid-copy.
  volatile int64_t sequence;
  uint32_t width;
  uint32_t height;
  uint32_t stride;   // bytes per row of the writer's frame
  uint32_t format;   // kFormatBgra
  uint64_t timestamp100ns;  // writer clock, informational
  uint8_t pixels[kSlotBytes];
};

struct Shared {
  uint32_t magic;
  uint32_t version;
  uint32_t slotCount;
  uint32_t slotBytes;
  uint32_t maxWidth;
  uint32_t maxHeight;
  // GetTickCount64() from the writer, refreshed about once per second. The
  // filter uses it only to distinguish "Studio not running" from "Studio is
  // running but has not produced a frame yet".
  volatile int64_t heartbeatMs;
  uint32_t writerPid;
  uint32_t reserved0;
  Slot slots[kSlotCount];
};

#pragma pack(pop)

constexpr size_t kMappedBytes = sizeof(Shared);

}  // namespace moonlight_vcam

#endif  // MOONLIGHT_VCAM_SHARED_H
