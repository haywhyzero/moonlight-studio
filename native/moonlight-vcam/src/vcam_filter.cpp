// Moonlight Studio virtual camera - DirectShow source filter implementation.
//
// Design notes:
//   * One capture pin exposing RGB32, RGB24 and YUY2 at a small set of sizes.
//   * Frames come from a named shared-memory ring written by the Dart side
//     (see vcam_shared.h). No writer means a visible "waiting" test pattern,
//     never a hang or a crash.
//   * Pacing uses the graph clock when one is supplied, otherwise
//     GetTickCount64, and always delivers at the negotiated frame interval.
//
// Deliberately no dependency on the DirectShow base classes.

// windows.h defines min/max as macros, which breaks std::min/std::max.
#ifndef NOMINMAX
#define NOMINMAX
#endif

#include "vcam_filter.h"

#include <dshow.h>
#include <mmsystem.h>
#include <oleauto.h>
#include <stdint.h>
#include <string.h>

#include <algorithm>
#include <new>
#include <vector>

// One-millisecond waitable timers (Windows 10 1803+). Defined here because the
// build targets Windows 7 where the SDK header may not declare it.
#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

#include "vcam_shared.h"

#pragma comment(lib, "strmiids.lib")
#pragma comment(lib, "quartz.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "uuid.lib")

// {8F2C4A51-3D7B-4C1E-9A55-2B7E104D8C61}
const CLSID CLSID_MoonlightVcam = {
    0x8f2c4a51, 0x3d7b, 0x4c1e,
    {0x9a, 0x55, 0x2b, 0x7e, 0x10, 0x4d, 0x8c, 0x61}};

// {5D1B9C2E-7A44-4F68-8B3D-1C9E5A2F7D40}
const GUID GUID_MoonlightVcamInstance = {
    0x5d1b9c2e, 0x7a44, 0x4f68,
    {0x8b, 0x3d, 0x1c, 0x9e, 0x5a, 0x2f, 0x7d, 0x40}};

const wchar_t kMoonlightVcamName[] = L"Moonlight Studio Camera";

namespace {

// ---------------------------------------------------------------------------
// Media type helpers
// ---------------------------------------------------------------------------

struct FormatDesc {
  const GUID* subtype;
  WORD bitCount;
  DWORD compression;
};

struct SizeDesc {
  int width;
  int height;
};

const FormatDesc kFormats[] = {
    {&MEDIASUBTYPE_RGB32, 32, BI_RGB},
    {&MEDIASUBTYPE_RGB24, 24, BI_RGB},
    {&MEDIASUBTYPE_YUY2, 16, MAKEFOURCC('Y', 'U', 'Y', '2')},
};

const SizeDesc kSizes[] = {
    {640, 480}, {640, 360}, {1280, 720}, {320, 240}, {160, 120},
};

const int kFrameRates[] = {30, 15, 5};

const int kFormatCount = (int)(sizeof(kFormats) / sizeof(kFormats[0]));
const int kSizeCount = (int)(sizeof(kSizes) / sizeof(kSizes[0]));
const int kFrameRateCount = (int)(sizeof(kFrameRates) / sizeof(kFrameRates[0]));
const int kCapsCount = kFormatCount * kSizeCount * kFrameRateCount;

int RowBytes(int width, WORD bitCount, DWORD compression) {
  if (compression == MAKEFOURCC('Y', 'U', 'Y', '2')) return width * 2;
  if (bitCount == 32) return width * 4;
  return (width * 3 + 3) & ~3;
}

void FreeMediaType(AM_MEDIA_TYPE& mt) {
  if (mt.cbFormat != 0) {
    CoTaskMemFree(mt.pbFormat);
    mt.cbFormat = 0;
    mt.pbFormat = nullptr;
  }
  if (mt.pUnk != nullptr) {
    mt.pUnk->Release();
    mt.pUnk = nullptr;
  }
}

HRESULT CopyMediaType(AM_MEDIA_TYPE* dest, const AM_MEDIA_TYPE* src) {
  *dest = *src;
  if (src->cbFormat != 0) {
    dest->pbFormat = (BYTE*)CoTaskMemAlloc(src->cbFormat);
    if (dest->pbFormat == nullptr) {
      *dest = AM_MEDIA_TYPE();
      return E_OUTOFMEMORY;
    }
    memcpy(dest->pbFormat, src->pbFormat, src->cbFormat);
  }
  if (src->pUnk != nullptr) src->pUnk->AddRef();
  return S_OK;
}

// Frames are delivered bottom-up because that is what the DirectShow RGB
// convention (positive biHeight) means; ConvertToOutput flips the rows.
HRESULT FillVideoInfo(AM_MEDIA_TYPE* mt, int width, int height,
                      const GUID& subtype, WORD bitCount, DWORD compression,
                      int fps) {
  ZeroMemory(mt, sizeof(*mt));
  mt->majortype = MEDIATYPE_Video;
  mt->subtype = subtype;
  mt->bFixedSizeSamples = TRUE;
  mt->bTemporalCompression = FALSE;
  mt->formattype = FORMAT_VideoInfo;
  mt->cbFormat = sizeof(VIDEOINFOHEADER);
  mt->pbFormat = (BYTE*)CoTaskMemAlloc(sizeof(VIDEOINFOHEADER));
  if (mt->pbFormat == nullptr) {
    mt->cbFormat = 0;
    return E_OUTOFMEMORY;
  }
  VIDEOINFOHEADER* vih = (VIDEOINFOHEADER*)mt->pbFormat;
  ZeroMemory(vih, sizeof(*vih));
  vih->AvgTimePerFrame = 10000000LL / (fps > 0 ? fps : 30);
  vih->rcSource = RECT{0, 0, width, height};
  vih->rcTarget = RECT{0, 0, width, height};
  vih->bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  vih->bmiHeader.biWidth = width;
  vih->bmiHeader.biHeight = height;
  vih->bmiHeader.biPlanes = 1;
  vih->bmiHeader.biBitCount = bitCount;
  vih->bmiHeader.biCompression = compression;
  vih->bmiHeader.biSizeImage = RowBytes(width, bitCount, compression) * height;
  mt->lSampleSize = vih->bmiHeader.biSizeImage;
  return S_OK;
}

HRESULT CapsToMediaType(int index, AM_MEDIA_TYPE* mt) {
  if (index < 0 || index >= kCapsCount) return E_INVALIDARG;
  const int perFormat = kSizeCount * kFrameRateCount;
  const int format = index / perFormat;
  const int rest = index % perFormat;
  const int size = rest / kFrameRateCount;
  const int rate = rest % kFrameRateCount;
  return FillVideoInfo(mt, kSizes[size].width, kSizes[size].height,
                       *kFormats[format].subtype, kFormats[format].bitCount,
                       kFormats[format].compression, kFrameRates[rate]);
}

// Finds the format descriptor for an incoming media type, or nullptr.
const FormatDesc* FindFormat(const AM_MEDIA_TYPE* mt) {
  if (mt == nullptr) return nullptr;
  for (int i = 0; i < kFormatCount; ++i) {
    if (IsEqualGUID(mt->subtype, *kFormats[i].subtype)) return &kFormats[i];
  }
  return nullptr;
}

// True when two media types describe the same video geometry and encoding.
bool SameVideoFormat(const AM_MEDIA_TYPE& a, const AM_MEDIA_TYPE& b) {
  if (!IsEqualGUID(a.subtype, b.subtype)) return false;
  if (!IsEqualGUID(a.formattype, b.formattype)) return false;
  if (a.cbFormat < sizeof(VIDEOINFOHEADER) ||
      b.cbFormat < sizeof(VIDEOINFOHEADER)) {
    return false;
  }
  const VIDEOINFOHEADER* va = (const VIDEOINFOHEADER*)a.pbFormat;
  const VIDEOINFOHEADER* vb = (const VIDEOINFOHEADER*)b.pbFormat;
  return va->bmiHeader.biWidth == vb->bmiHeader.biWidth &&
         va->bmiHeader.biHeight == vb->bmiHeader.biHeight &&
         va->bmiHeader.biBitCount == vb->bmiHeader.biBitCount &&
         va->bmiHeader.biCompression == vb->bmiHeader.biCompression;
}

bool IsSupportedVideoType(const AM_MEDIA_TYPE* mt, int* width, int* height) {
  if (mt == nullptr) return false;
  if (!IsEqualGUID(mt->majortype, MEDIATYPE_Video)) return false;
  if (!IsEqualGUID(mt->formattype, FORMAT_VideoInfo)) return false;
  if (mt->cbFormat < sizeof(VIDEOINFOHEADER)) return false;
  if (FindFormat(mt) == nullptr) return false;
  const VIDEOINFOHEADER* vih = (const VIDEOINFOHEADER*)mt->pbFormat;
  const int w = vih->bmiHeader.biWidth;
  const int h = vih->bmiHeader.biHeight < 0 ? -vih->bmiHeader.biHeight
                                            : vih->bmiHeader.biHeight;
  if (w <= 0 || h <= 0 || w > (int)moonlight_vcam::kMaxWidth ||
      h > (int)moonlight_vcam::kMaxHeight) {
    return false;
  }
  for (int i = 0; i < kSizeCount; ++i) {
    if (kSizes[i].width == w && kSizes[i].height == h) {
      if (width != nullptr) *width = w;
      if (height != nullptr) *height = h;
      return true;
    }
  }
  return false;
}

inline BYTE ClampByte(int value) {
  if (value < 0) return 0;
  if (value > 255) return 255;
  return (BYTE)value;
}

// Converts one BGRA frame (top-down) into the negotiated output format,
// scaling with nearest-neighbour and writing bottom-up.
void ConvertToOutput(const uint8_t* src, int srcWidth, int srcHeight,
                     int srcStride, uint8_t* dst, int dstStride, int dstWidth,
                     int dstHeight, WORD bitCount, DWORD compression) {
  const bool yuy2 = compression == MAKEFOURCC('Y', 'U', 'Y', '2');
  const bool directWidth = !yuy2 && srcWidth == dstWidth;

  for (int y = 0; y < dstHeight; ++y) {
    const int srcY = (int)((int64_t)y * srcHeight / dstHeight);
    const uint8_t* srcRow = src + (size_t)srcY * srcStride;
    uint8_t* dstRow = dst + (size_t)(dstHeight - 1 - y) * dstStride;

    if (directWidth && bitCount == 32) {
      memcpy(dstRow, srcRow, (size_t)dstWidth * 4);
      for (int x = 3; x < dstWidth * 4; x += 4) dstRow[x] = 0xFF;
      continue;
    }
    if (directWidth && bitCount == 24) {
      for (int x = 0; x < dstWidth; ++x) {
        dstRow[x * 3 + 0] = srcRow[x * 4 + 0];
        dstRow[x * 3 + 1] = srcRow[x * 4 + 1];
        dstRow[x * 3 + 2] = srcRow[x * 4 + 2];
      }
      continue;
    }
    if (!yuy2) {
      for (int x = 0; x < dstWidth; ++x) {
        const int srcX = (int)((int64_t)x * srcWidth / dstWidth);
        const uint8_t* p = srcRow + (size_t)srcX * 4;
        if (bitCount == 32) {
          dstRow[x * 4 + 0] = p[0];
          dstRow[x * 4 + 1] = p[1];
          dstRow[x * 4 + 2] = p[2];
          dstRow[x * 4 + 3] = 0xFF;
        } else {
          dstRow[x * 3 + 0] = p[0];
          dstRow[x * 3 + 1] = p[1];
          dstRow[x * 3 + 2] = p[2];
        }
      }
      continue;
    }
    for (int x = 0; x < dstWidth; x += 2) {
      const int sx0 = (int)((int64_t)x * srcWidth / dstWidth);
      const int sx1 = (int)((int64_t)(x + 1) * srcWidth / dstWidth);
      const uint8_t* p0 = srcRow + (size_t)sx0 * 4;
      const uint8_t* p1 = srcRow + (size_t)std::min(sx1, srcWidth - 1) * 4;
      const int r = (p0[2] + p1[2]) / 2;
      const int g = (p0[1] + p1[1]) / 2;
      const int b = (p0[0] + p1[0]) / 2;
      const int y0 = ((66 * p0[2] + 129 * p0[1] + 25 * p0[0] + 128) >> 8) + 16;
      const int y1 = ((66 * p1[2] + 129 * p1[1] + 25 * p1[0] + 128) >> 8) + 16;
      const int u = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128;
      const int v = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128;
      dstRow[x * 2 + 0] = ClampByte(y0);
      dstRow[x * 2 + 1] = ClampByte(u);
      dstRow[x * 2 + 2] = ClampByte(y1);
      dstRow[x * 2 + 3] = ClampByte(v);
    }
  }
}

// ---------------------------------------------------------------------------
// Shared-memory reader
// ---------------------------------------------------------------------------

class SharedReader {
 public:
  ~SharedReader() { Close(); }

  // Copies the newest complete frame into `out` (stride * height bytes).
  // Returns false when Studio is not running or has not produced a frame yet.
  bool Read(std::vector<uint8_t>* out, int* width, int* height, int* stride) {
    if (!EnsureOpen()) return false;

    const moonlight_vcam::Shared* shared =
        (const moonlight_vcam::Shared*)m_view;
    if (shared->magic != moonlight_vcam::kMagic ||
        shared->version != moonlight_vcam::kVersion ||
        shared->slotCount != moonlight_vcam::kSlotCount) {
      Close();
      return false;
    }

    int best = -1;
    int64_t bestSequence = -1;
    for (int i = 0; i < (int)moonlight_vcam::kSlotCount; ++i) {
      const volatile int64_t sequence = shared->slots[i].sequence;
      if (sequence <= 0 || (sequence & 1) != 0) continue;
      if (sequence > bestSequence) {
        bestSequence = sequence;
        best = i;
      }
    }
    if (best < 0) return false;

    const moonlight_vcam::Slot* slot = &shared->slots[best];
    const int w = (int)slot->width;
    const int h = (int)slot->height;
    const int s = (int)slot->stride;
    if (w <= 0 || h <= 0 || w > (int)moonlight_vcam::kMaxWidth ||
        h > (int)moonlight_vcam::kMaxHeight || s < w * 4 ||
        s > (int)moonlight_vcam::kSlotStride) {
      return false;
    }
    const size_t bytes = (size_t)s * (size_t)h;
    if (bytes > moonlight_vcam::kSlotBytes) return false;

    out->resize(bytes);
    memcpy(out->data(), slot->pixels, bytes);

    // Discard the copy if the writer started a new frame while we read.
    const volatile int64_t after = shared->slots[best].sequence;
    if (after != bestSequence) return false;

    *width = w;
    *height = h;
    *stride = s;
    return true;
  }

  bool Attached() const { return m_view != nullptr; }

  // How long ago the writer last said it was alive, in ms, or -1 when there
  // is no writer at all.
  int64_t WriterAgeMs() const {
    if (m_view == nullptr) return -1;
    const moonlight_vcam::Shared* shared =
        (const moonlight_vcam::Shared*)m_view;
    const int64_t heartbeat = shared->heartbeatMs;
    if (heartbeat <= 0) return -1;
    return (int64_t)GetTickCount64() - heartbeat;
  }

 private:
  bool EnsureOpen() {
    if (m_view != nullptr) return true;
    const ULONGLONG now = GetTickCount64();
    if (now - m_lastAttempt < 500) return false;
    m_lastAttempt = now;

    m_map = OpenFileMappingW(FILE_MAP_READ, FALSE,
                             moonlight_vcam::kMappingName);
    if (m_map == nullptr) return false;
    m_view = MapViewOfFile(m_map, FILE_MAP_READ, 0, 0,
                           moonlight_vcam::kMappedBytes);
    if (m_view == nullptr) {
      CloseHandle(m_map);
      m_map = nullptr;
      return false;
    }
    return true;
  }

  void Close() {
    if (m_view != nullptr) {
      UnmapViewOfFile(m_view);
      m_view = nullptr;
    }
    if (m_map != nullptr) {
      CloseHandle(m_map);
      m_map = nullptr;
    }
  }

  HANDLE m_map = nullptr;
  void* m_view = nullptr;
  ULONGLONG m_lastAttempt = 0;
};

// ---------------------------------------------------------------------------
// Interfaces implemented by the pin
// ---------------------------------------------------------------------------

class CVcamFilter;
class CVcamPin;

class CEnumPins : public IEnumPins {
 public:
  CEnumPins(IPin* pin, HRESULT* hr) : m_ref(1), m_pin(pin), m_position(0) {
    if (pin != nullptr) pin->AddRef();
    if (hr != nullptr) *hr = S_OK;
  }

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IEnumPins)) {
      *ppv = static_cast<IEnumPins*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  STDMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&m_ref); }
  STDMETHODIMP_(ULONG) Release() override {
    const ULONG ref = InterlockedDecrement(&m_ref);
    if (ref == 0) delete this;
    return ref;
  }

  STDMETHODIMP Next(ULONG count, IPin** pins, ULONG* fetched) override {
    if (pins == nullptr) return E_POINTER;
    ULONG done = 0;
    while (done < count && m_pin != nullptr && m_position == 0) {
      m_pin->AddRef();
      pins[done++] = m_pin;
      m_position = 1;
    }
    if (fetched != nullptr) *fetched = done;
    return done == count ? S_OK : S_FALSE;
  }

  STDMETHODIMP Skip(ULONG count) override {
    if (count == 0) return S_OK;
    if (m_position != 0) return S_FALSE;
    m_position = 1;
    return count == 1 ? S_OK : S_FALSE;
  }

  STDMETHODIMP Reset() override {
    m_position = 0;
    return S_OK;
  }

  STDMETHODIMP Clone(IEnumPins** clone) override {
    if (clone == nullptr) return E_POINTER;
    CEnumPins* copy = new (std::nothrow) CEnumPins(m_pin, nullptr);
    if (copy == nullptr) return E_OUTOFMEMORY;
    copy->m_position = m_position;
    *clone = copy;
    return S_OK;
  }

 private:
  virtual ~CEnumPins() {
    if (m_pin != nullptr) m_pin->Release();
  }

  LONG m_ref;
  IPin* m_pin;
  size_t m_position;
};

class CEnumMediaTypes : public IEnumMediaTypes {
 public:
  explicit CEnumMediaTypes(HRESULT* hr) : m_ref(1), m_position(0) {
    if (hr != nullptr) *hr = S_OK;
  }

  ~CEnumMediaTypes() {
    for (AM_MEDIA_TYPE& mt : m_types) FreeMediaType(mt);
  }

  void Add(const AM_MEDIA_TYPE& mt) {
    AM_MEDIA_TYPE copy;
    if (SUCCEEDED(CopyMediaType(&copy, &mt))) m_types.push_back(copy);
  }

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (IsEqualIID(riid, IID_IUnknown) ||
        IsEqualIID(riid, IID_IEnumMediaTypes)) {
      *ppv = static_cast<IEnumMediaTypes*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  STDMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&m_ref); }
  STDMETHODIMP_(ULONG) Release() override {
    const ULONG ref = InterlockedDecrement(&m_ref);
    if (ref == 0) delete this;
    return ref;
  }

  STDMETHODIMP Next(ULONG count, AM_MEDIA_TYPE** types, ULONG* fetched) override {
    if (types == nullptr) return E_POINTER;
    ULONG done = 0;
    while (done < count && m_position < m_types.size()) {
      AM_MEDIA_TYPE* copy = (AM_MEDIA_TYPE*)CoTaskMemAlloc(sizeof(AM_MEDIA_TYPE));
      if (copy == nullptr) break;
      if (FAILED(CopyMediaType(copy, &m_types[m_position]))) {
        CoTaskMemFree(copy);
        break;
      }
      types[done++] = copy;
      ++m_position;
    }
    if (fetched != nullptr) *fetched = done;
    return done == count ? S_OK : S_FALSE;
  }

  STDMETHODIMP Skip(ULONG count) override {
    m_position = std::min(m_position + count, m_types.size());
    return m_position < m_types.size() ? S_OK : S_FALSE;
  }

  STDMETHODIMP Reset() override {
    m_position = 0;
    return S_OK;
  }

  STDMETHODIMP Clone(IEnumMediaTypes** clone) override {
    if (clone == nullptr) return E_POINTER;
    CEnumMediaTypes* copy = new (std::nothrow) CEnumMediaTypes(nullptr);
    if (copy == nullptr) return E_OUTOFMEMORY;
    for (AM_MEDIA_TYPE& mt : m_types) copy->Add(mt);
    copy->m_position = m_position;
    *clone = copy;
    return S_OK;
  }

 private:
  LONG m_ref;
  std::vector<AM_MEDIA_TYPE> m_types;
  size_t m_position;
};

// ---------------------------------------------------------------------------
// Pin
// ---------------------------------------------------------------------------

class CVcamPin : public IPin, public IAMStreamConfig, public IKsPropertySet {
 public:
  CVcamPin(CVcamFilter* owner, HRESULT* hr);
  ~CVcamPin();

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
  STDMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&m_ref); }
  STDMETHODIMP_(ULONG) Release() override;

  // IPin
  STDMETHODIMP Connect(IPin* receivePin, const AM_MEDIA_TYPE* mt) override;
  STDMETHODIMP ReceiveConnection(IPin* connector,
                                 const AM_MEDIA_TYPE* mt) override;
  STDMETHODIMP Disconnect() override;
  STDMETHODIMP ConnectedTo(IPin** pin) override;
  STDMETHODIMP ConnectionMediaType(AM_MEDIA_TYPE* mt) override;
  STDMETHODIMP QueryPinInfo(PIN_INFO* info) override;
  STDMETHODIMP QueryDirection(PIN_DIRECTION* direction) override;
  STDMETHODIMP QueryId(LPWSTR* id) override;
  STDMETHODIMP QueryAccept(const AM_MEDIA_TYPE* mt) override;
  STDMETHODIMP EnumMediaTypes(IEnumMediaTypes** types) override;
  STDMETHODIMP QueryInternalConnections(IPin** pins, ULONG* count) override;
  STDMETHODIMP EndOfStream() override;
  STDMETHODIMP BeginFlush() override;
  STDMETHODIMP EndFlush() override;
  STDMETHODIMP NewSegment(REFERENCE_TIME start, REFERENCE_TIME stop,
                          double rate) override;

  // IAMStreamConfig
  STDMETHODIMP SetFormat(AM_MEDIA_TYPE* mt) override;
  STDMETHODIMP GetFormat(AM_MEDIA_TYPE** mt) override;
  STDMETHODIMP GetNumberOfCapabilities(int* count, int* size) override;
  STDMETHODIMP GetStreamCaps(int index, AM_MEDIA_TYPE** mt,
                             BYTE* scc) override;

  // IKsPropertySet
  // DirectShow readers (ffmpeg, capture graph builder, browsers) ask the pin
  // for AMPROPERTY_PIN_CATEGORY through this interface; without it the pin is
  // unclassified and consumers treat the device as unusable.
  STDMETHODIMP Set(REFGUID, DWORD, LPVOID, DWORD, LPVOID, DWORD) override {
    return E_NOTIMPL;
  }
  STDMETHODIMP Get(REFGUID propSet, DWORD id, LPVOID instanceData,
                   DWORD instanceSize, LPVOID propData, DWORD propSize,
                   DWORD* returned) override;
  STDMETHODIMP QuerySupported(REFGUID propSet, DWORD id,
                              DWORD* support) override;

  void Orphan() {
    EnterCriticalSection(&m_lock);
    m_owner = nullptr;
    LeaveCriticalSection(&m_lock);
  }

  bool IsConnected() {
    EnterCriticalSection(&m_lock);
    const bool connected = m_input != nullptr;
    LeaveCriticalSection(&m_lock);
    return connected;
  }

 private:
  friend class CVcamFilter;

  HRESULT StoreMediaType(const AM_MEDIA_TYPE* mt);
  void ClearConnection();

  LONG m_ref;
  CVcamFilter* m_owner;
  IPin* m_peer;
  IMemInputPin* m_input;
  IMemAllocator* m_allocator;
  AM_MEDIA_TYPE m_mt;
  bool m_hasMt;
  CRITICAL_SECTION m_lock;
};

// ---------------------------------------------------------------------------
// Filter
// ---------------------------------------------------------------------------

class CVcamFilter : public IBaseFilter,
                    public IAMFilterMiscFlags,
                    public IPersistPropertyBag {
 public:
  CVcamFilter(IUnknown* outer, HRESULT* hr);
  ~CVcamFilter();

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
  STDMETHODIMP_(ULONG) AddRef() override { return InterlockedIncrement(&m_ref); }
  STDMETHODIMP_(ULONG) Release() override;

  // IPersist
  STDMETHODIMP GetClassID(CLSID* clsid) override;

  // IMediaFilter
  STDMETHODIMP Stop() override;
  STDMETHODIMP Pause() override;
  STDMETHODIMP Run(REFERENCE_TIME startTime) override;
  STDMETHODIMP GetState(DWORD timeoutMs, FILTER_STATE* state) override;
  STDMETHODIMP SetSyncSource(IReferenceClock* clock) override;
  STDMETHODIMP GetSyncSource(IReferenceClock** clock) override;

  // IBaseFilter
  STDMETHODIMP EnumPins(IEnumPins** pins) override;
  STDMETHODIMP FindPin(LPCWSTR id, IPin** pin) override;
  STDMETHODIMP QueryFilterInfo(FILTER_INFO* info) override;
  STDMETHODIMP JoinFilterGraph(IFilterGraph* graph, LPCWSTR name) override;
  STDMETHODIMP QueryVendorInfo(LPWSTR* vendor) override;

  // IAMFilterMiscFlags
  STDMETHODIMP_(ULONG) GetMiscFlags() override {
    return AM_FILTER_MISC_FLAGS_IS_SOURCE;
  }

  // IPersistPropertyBag
  STDMETHODIMP InitNew() override { return S_OK; }
  STDMETHODIMP Load(IPropertyBag* bag, IErrorLog* log) override;
  STDMETHODIMP Save(IPropertyBag* bag, BOOL clearDirty, BOOL saveAllProperties)
      override {
    return E_NOTIMPL;
  }

  void OnPinDisconnected() { StopThread(); }

 private:
  static DWORD WINAPI ThreadEntry(LPVOID context);
  DWORD ThreadProc();

  void StartThread();
  void StopThread();
  void DeliverFrame();
  void FillPlaceholder(uint8_t* dst, int width, int height, int stride);
  REFERENCE_TIME StreamTime();

  LONG m_ref;
  CVcamPin* m_pin;
  IFilterGraph* m_graph;
  IReferenceClock* m_clock;
  FILTER_STATE m_state;
  HANDLE m_thread;
  bool m_threadStop;
  HANDLE m_wake;
  HANDLE m_timer;
  wchar_t m_name[128];
  CRITICAL_SECTION m_lock;
  ULONGLONG m_startTick;
  REFERENCE_TIME m_startTime;
  uint64_t m_frameCount;
  std::vector<uint8_t> m_source;
  SharedReader m_reader;
};

// ---------------------------------------------------------------------------
// Pin implementation
// ---------------------------------------------------------------------------

CVcamPin::CVcamPin(CVcamFilter* owner, HRESULT* hr)
    : m_ref(1),
      m_owner(owner),
      m_peer(nullptr),
      m_input(nullptr),
      m_allocator(nullptr),
      m_hasMt(false) {
  InitializeCriticalSection(&m_lock);
  ZeroMemory(&m_mt, sizeof(m_mt));
  if (hr != nullptr) *hr = S_OK;
}

CVcamPin::~CVcamPin() {
  ClearConnection();
  DeleteCriticalSection(&m_lock);
}

STDMETHODIMP CVcamPin::QueryInterface(REFIID riid, void** ppv) {
  if (ppv == nullptr) return E_POINTER;
  if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IPin)) {
    *ppv = static_cast<IPin*>(this);
  } else if (IsEqualIID(riid, IID_IAMStreamConfig)) {
    *ppv = static_cast<IAMStreamConfig*>(this);
  } else if (IsEqualIID(riid, IID_IKsPropertySet)) {
    *ppv = static_cast<IKsPropertySet*>(this);
  } else {
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  AddRef();
  return S_OK;
}

STDMETHODIMP_(ULONG) CVcamPin::Release() {
  const ULONG ref = InterlockedDecrement(&m_ref);
  // The critical section is deleted by the destructor, after ClearConnection
  // has used it; deleting it here would free the lock while still in use.
  if (ref == 0) delete this;
  return ref;
}

HRESULT CVcamPin::StoreMediaType(const AM_MEDIA_TYPE* mt) {
  EnterCriticalSection(&m_lock);
  if (m_hasMt) FreeMediaType(m_mt);
  const HRESULT hr = CopyMediaType(&m_mt, mt);
  m_hasMt = SUCCEEDED(hr);
  LeaveCriticalSection(&m_lock);
  return hr;
}

void CVcamPin::ClearConnection() {
  EnterCriticalSection(&m_lock);
  if (m_allocator != nullptr) {
    m_allocator->Decommit();
    m_allocator->Release();
    m_allocator = nullptr;
  }
  if (m_input != nullptr) {
    m_input->Release();
    m_input = nullptr;
  }
  if (m_peer != nullptr) {
    m_peer->Release();
    m_peer = nullptr;
  }
  if (m_hasMt) {
    FreeMediaType(m_mt);
    m_hasMt = false;
  }
  LeaveCriticalSection(&m_lock);
}

STDMETHODIMP CVcamPin::Connect(IPin* receivePin, const AM_MEDIA_TYPE* mt) {
  if (receivePin == nullptr) return E_POINTER;
  IMemInputPin* input = nullptr;
  HRESULT hr = receivePin->QueryInterface(IID_IMemInputPin, (void**)&input);
  if (FAILED(hr) || input == nullptr) return VFW_E_TYPE_NOT_ACCEPTED;

  AM_MEDIA_TYPE chosen;
  ZeroMemory(&chosen, sizeof(chosen));
  bool haveChosen = false;
  if (mt == nullptr) {
    // A caller that already selected a format through IAMStreamConfig expects
    // that format to be used when it connects without a type; only fall back
    // to a default when no format was ever chosen.
    EnterCriticalSection(&m_lock);
    if (m_hasMt && SUCCEEDED(CopyMediaType(&chosen, &m_mt))) haveChosen = true;
    LeaveCriticalSection(&m_lock);
    if (!haveChosen) {
      if (FAILED(FillVideoInfo(&chosen, 640, 480, MEDIASUBTYPE_RGB32, 32,
                               BI_RGB, 30))) {
        input->Release();
        return E_OUTOFMEMORY;
      }
      haveChosen = true;
    }
    mt = &chosen;
  }

  if (FAILED(QueryAccept(mt))) {
    if (haveChosen) FreeMediaType(chosen);
    input->Release();
    return VFW_E_TYPE_NOT_ACCEPTED;
  }
  hr = receivePin->ReceiveConnection(this, mt);
  if (FAILED(hr)) {
    if (haveChosen) FreeMediaType(chosen);
    input->Release();
    return hr;
  }
  if (FAILED(StoreMediaType(mt))) {
    if (haveChosen) FreeMediaType(chosen);
    receivePin->Disconnect();
    input->Release();
    return E_OUTOFMEMORY;
  }
  if (haveChosen) FreeMediaType(chosen);

  IMemAllocator* allocator = nullptr;
  hr = input->GetAllocator(&allocator);
  if (FAILED(hr) || allocator == nullptr) {
    hr = CoCreateInstance(CLSID_MemoryAllocator, nullptr, CLSCTX_INPROC_SERVER,
                          IID_IMemAllocator, (void**)&allocator);
  }
  if (FAILED(hr) || allocator == nullptr) {
    receivePin->Disconnect();
    input->Release();
    return hr;
  }

  AM_MEDIA_TYPE current;
  ZeroMemory(&current, sizeof(current));
  if (SUCCEEDED(ConnectionMediaType(&current))) {
    ALLOCATOR_PROPERTIES requested = {};
    requested.cBuffers = 3;
    requested.cbBuffer = (long)current.lSampleSize;
    requested.cbAlign = 1;
    requested.cbPrefix = 0;
    ALLOCATOR_PROPERTIES actual = {};
    allocator->SetProperties(&requested, &actual);
    FreeMediaType(current);
  }
  input->NotifyAllocator(allocator, FALSE);

  EnterCriticalSection(&m_lock);
  m_peer = receivePin;
  m_peer->AddRef();
  m_input = input;
  m_allocator = allocator;
  LeaveCriticalSection(&m_lock);
  return S_OK;
}

STDMETHODIMP CVcamPin::ReceiveConnection(IPin* connector,
                                         const AM_MEDIA_TYPE* mt) {
  // We are an output pin; downstream pins call Connect, not this.
  (void)connector;
  (void)mt;
  return E_UNEXPECTED;
}

STDMETHODIMP CVcamPin::Disconnect() {
  IPin* peer = nullptr;
  EnterCriticalSection(&m_lock);
  peer = m_peer;
  m_peer = nullptr;
  LeaveCriticalSection(&m_lock);

  if (peer != nullptr) {
    peer->Disconnect();
    peer->Release();
  }
  ClearConnection();
  if (m_owner != nullptr) m_owner->OnPinDisconnected();
  return S_OK;
}

STDMETHODIMP CVcamPin::ConnectedTo(IPin** pin) {
  if (pin == nullptr) return E_POINTER;
  EnterCriticalSection(&m_lock);
  *pin = m_peer;
  if (*pin != nullptr) (*pin)->AddRef();
  LeaveCriticalSection(&m_lock);
  return *pin != nullptr ? S_OK : VFW_E_NOT_CONNECTED;
}

STDMETHODIMP CVcamPin::ConnectionMediaType(AM_MEDIA_TYPE* mt) {
  if (mt == nullptr) return E_POINTER;
  EnterCriticalSection(&m_lock);
  if (!m_hasMt) {
    LeaveCriticalSection(&m_lock);
    return VFW_E_NOT_CONNECTED;
  }
  const HRESULT hr = CopyMediaType(mt, &m_mt);
  LeaveCriticalSection(&m_lock);
  return hr;
}

STDMETHODIMP CVcamPin::QueryPinInfo(PIN_INFO* info) {
  if (info == nullptr) return E_POINTER;
  info->pFilter = nullptr;
  if (m_owner != nullptr) {
    info->pFilter = static_cast<IBaseFilter*>(m_owner);
    info->pFilter->AddRef();
  }
  info->dir = PINDIR_OUTPUT;
  wcsncpy_s(info->achName, L"Capture", _TRUNCATE);
  return S_OK;
}

STDMETHODIMP CVcamPin::QueryDirection(PIN_DIRECTION* direction) {
  if (direction == nullptr) return E_POINTER;
  *direction = PINDIR_OUTPUT;
  return S_OK;
}

STDMETHODIMP CVcamPin::QueryId(LPWSTR* id) {
  if (id == nullptr) return E_POINTER;
  const wchar_t* name = L"Capture";
  const size_t bytes = (wcslen(name) + 1) * sizeof(wchar_t);
  *id = (LPWSTR)CoTaskMemAlloc(bytes);
  if (*id == nullptr) return E_OUTOFMEMORY;
  memcpy(*id, name, bytes);
  return S_OK;
}

STDMETHODIMP CVcamPin::QueryAccept(const AM_MEDIA_TYPE* mt) {
  return IsSupportedVideoType(mt, nullptr, nullptr) ? S_OK
                                                   : S_FALSE;
}

STDMETHODIMP CVcamPin::EnumMediaTypes(IEnumMediaTypes** types) {
  if (types == nullptr) return E_POINTER;
  CEnumMediaTypes* enumerator = new (std::nothrow) CEnumMediaTypes(nullptr);
  if (enumerator == nullptr) return E_OUTOFMEMORY;

  // Offer the currently selected format first so a downstream filter that
  // simply takes the first acceptable type keeps the format the caller asked
  // for through IAMStreamConfig.
  AM_MEDIA_TYPE stored;
  ZeroMemory(&stored, sizeof(stored));
  bool hasStored = false;
  EnterCriticalSection(&m_lock);
  if (m_hasMt) hasStored = SUCCEEDED(CopyMediaType(&stored, &m_mt));
  LeaveCriticalSection(&m_lock);
  if (hasStored) enumerator->Add(stored);

  for (int i = 0; i < kCapsCount; ++i) {
    AM_MEDIA_TYPE mt;
    ZeroMemory(&mt, sizeof(mt));
    if (SUCCEEDED(CapsToMediaType(i, &mt))) {
      if (!hasStored || !SameVideoFormat(mt, stored)) enumerator->Add(mt);
      FreeMediaType(mt);
    }
  }
  if (hasStored) FreeMediaType(stored);
  *types = enumerator;
  return S_OK;
}

STDMETHODIMP CVcamPin::QueryInternalConnections(IPin** pins, ULONG* count) {
  (void)pins;
  if (count != nullptr) *count = 0;
  return E_NOTIMPL;
}

STDMETHODIMP CVcamPin::EndOfStream() {
  EnterCriticalSection(&m_lock);
  IPin* peer = m_peer;
  if (peer != nullptr) peer->AddRef();
  LeaveCriticalSection(&m_lock);
  if (peer == nullptr) return S_FALSE;
  const HRESULT hr = peer->EndOfStream();
  peer->Release();
  return hr;
}

STDMETHODIMP CVcamPin::BeginFlush() {
  EnterCriticalSection(&m_lock);
  IPin* peer = m_peer;
  if (peer != nullptr) peer->AddRef();
  LeaveCriticalSection(&m_lock);
  if (peer == nullptr) return S_FALSE;
  const HRESULT hr = peer->BeginFlush();
  peer->Release();
  return hr;
}

STDMETHODIMP CVcamPin::EndFlush() {
  EnterCriticalSection(&m_lock);
  IPin* peer = m_peer;
  if (peer != nullptr) peer->AddRef();
  LeaveCriticalSection(&m_lock);
  if (peer == nullptr) return S_FALSE;
  const HRESULT hr = peer->EndFlush();
  peer->Release();
  return hr;
}

STDMETHODIMP CVcamPin::NewSegment(REFERENCE_TIME start, REFERENCE_TIME stop,
                                  double rate) {
  EnterCriticalSection(&m_lock);
  IPin* peer = m_peer;
  if (peer != nullptr) peer->AddRef();
  LeaveCriticalSection(&m_lock);
  if (peer == nullptr) return S_FALSE;
  const HRESULT hr = peer->NewSegment(start, stop, rate);
  peer->Release();
  return hr;
}

STDMETHODIMP CVcamPin::SetFormat(AM_MEDIA_TYPE* mt) {
  if (!IsSupportedVideoType(mt, nullptr, nullptr)) return E_INVALIDARG;
  EnterCriticalSection(&m_lock);
  if (m_peer != nullptr) {
    LeaveCriticalSection(&m_lock);
    return VFW_E_ALREADY_CONNECTED;
  }
  LeaveCriticalSection(&m_lock);
  return StoreMediaType(mt);
}

STDMETHODIMP CVcamPin::GetFormat(AM_MEDIA_TYPE** mt) {
  if (mt == nullptr) return E_POINTER;

  AM_MEDIA_TYPE* result =
      (AM_MEDIA_TYPE*)CoTaskMemAlloc(sizeof(AM_MEDIA_TYPE));
  if (result == nullptr) return E_OUTOFMEMORY;
  ZeroMemory(result, sizeof(*result));

  EnterCriticalSection(&m_lock);
  HRESULT hr = S_OK;
  if (m_hasMt) {
    hr = CopyMediaType(result, &m_mt);
  } else {
    hr = FillVideoInfo(result, 640, 480, MEDIASUBTYPE_RGB32, 32, BI_RGB, 30);
  }
  LeaveCriticalSection(&m_lock);

  if (FAILED(hr)) {
    FreeMediaType(*result);
    CoTaskMemFree(result);
    return hr;
  }
  *mt = result;
  return S_OK;
}

STDMETHODIMP CVcamPin::GetNumberOfCapabilities(int* count, int* size) {
  if (count == nullptr || size == nullptr) return E_POINTER;
  *count = kCapsCount;
  *size = sizeof(VIDEO_STREAM_CONFIG_CAPS);
  return S_OK;
}

// ---------------------------------------------------------------------------
// IKsPropertySet
// ---------------------------------------------------------------------------

STDMETHODIMP CVcamPin::Get(REFGUID propSet, DWORD id, LPVOID instanceData,
                           DWORD instanceSize, LPVOID propData, DWORD propSize,
                           DWORD* returned) {
  (void)instanceData;
  (void)instanceSize;
  if (returned != nullptr) *returned = 0;
  if (!IsEqualGUID(propSet, AMPROPSETID_Pin)) return E_PROP_SET_UNSUPPORTED;

  if (id == AMPROPERTY_PIN_CATEGORY) {
    if (returned == nullptr) return E_POINTER;
    *returned = sizeof(GUID);
    if (propData == nullptr) return S_OK;  // size query
    if (propSize < sizeof(GUID)) return E_UNEXPECTED;
    memcpy(propData, &PIN_CATEGORY_CAPTURE, sizeof(GUID));
    return S_OK;
  }
  return E_PROP_ID_UNSUPPORTED;
}

STDMETHODIMP CVcamPin::QuerySupported(REFGUID propSet, DWORD id,
                                      DWORD* support) {
  if (support == nullptr) return E_POINTER;
  if (!IsEqualGUID(propSet, AMPROPSETID_Pin)) return E_PROP_SET_UNSUPPORTED;
  if (id == AMPROPERTY_PIN_CATEGORY) {
    *support = KSPROPERTY_SUPPORT_GET;
    return S_OK;
  }
  return E_PROP_ID_UNSUPPORTED;
}

STDMETHODIMP CVcamPin::GetStreamCaps(int index, AM_MEDIA_TYPE** mt,
                                     BYTE* scc) {
  if (mt == nullptr || scc == nullptr) return E_POINTER;
  if (index < 0 || index >= kCapsCount) return E_INVALIDARG;

  const int perFormat = kSizeCount * kFrameRateCount;
  const int sizeIndex = (index % perFormat) / kFrameRateCount;

  AM_MEDIA_TYPE* result =
      (AM_MEDIA_TYPE*)CoTaskMemAlloc(sizeof(AM_MEDIA_TYPE));
  if (result == nullptr) return E_OUTOFMEMORY;
  if (FAILED(CapsToMediaType(index, result))) {
    CoTaskMemFree(result);
    return E_INVALIDARG;
  }

  VIDEO_STREAM_CONFIG_CAPS* caps = (VIDEO_STREAM_CONFIG_CAPS*)scc;
  ZeroMemory(caps, sizeof(*caps));
  caps->guid = FORMAT_VideoInfo;
  caps->VideoStandard = AnalogVideo_None;
  const int w = kSizes[sizeIndex].width;
  const int h = kSizes[sizeIndex].height;
  caps->InputSize = SIZE{w, h};
  caps->MinCroppingSize = SIZE{w, h};
  caps->MaxCroppingSize = SIZE{w, h};
  caps->CropGranularityX = w;
  caps->CropGranularityY = h;
  caps->CropAlignX = 1;
  caps->CropAlignY = 1;
  caps->MinOutputSize = SIZE{w, h};
  caps->MaxOutputSize = SIZE{w, h};
  caps->OutputGranularityX = 1;
  caps->OutputGranularityY = 1;
  caps->StretchTapsX = 0;
  caps->StretchTapsY = 0;
  caps->ShrinkTapsX = 0;
  caps->ShrinkTapsY = 0;
  caps->MinFrameInterval = 10000000LL / 30;
  caps->MaxFrameInterval = 10000000LL / 5;
  caps->MinBitsPerSecond = w * h * 16 * 5;
  caps->MaxBitsPerSecond = w * h * 32 * 30;

  *mt = result;
  return S_OK;
}

// ---------------------------------------------------------------------------
// Filter implementation
// ---------------------------------------------------------------------------

CVcamFilter::CVcamFilter(IUnknown* outer, HRESULT* hr)
    : m_ref(1),
      m_pin(nullptr),
      m_graph(nullptr),
      m_clock(nullptr),
      m_state(State_Stopped),
      m_thread(nullptr),
      m_threadStop(false),
      m_wake(nullptr),
      m_timer(nullptr),
      m_startTick(0),
      m_startTime(0),
      m_frameCount(0) {
  (void)outer;
  MoonlightVcamObjectAdd();
  InitializeCriticalSection(&m_lock);
  m_name[0] = 0;
  m_wake = CreateEventW(nullptr, FALSE, FALSE, nullptr);

  // The default Windows timer granularity is ~15.6 ms, which turns a 33 ms
  // frame interval into ~47 ms and caps the camera at ~21 fps. A high
  // resolution waitable timer keeps 30 fps without raising the system-wide
  // timer resolution.
  m_timer = CreateWaitableTimerExW(nullptr, nullptr,
                                   CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                   TIMER_ALL_ACCESS);
  if (m_timer == nullptr) m_timer = CreateWaitableTimerW(nullptr, FALSE, nullptr);

  HRESULT pinHr = S_OK;
  m_pin = new (std::nothrow) CVcamPin(this, &pinHr);
  if (m_pin == nullptr || FAILED(pinHr)) {
    if (hr != nullptr) *hr = E_OUTOFMEMORY;
    return;
  }
  if (hr != nullptr) *hr = S_OK;
}

CVcamFilter::~CVcamFilter() {
  StopThread();
  if (m_wake != nullptr) CloseHandle(m_wake);
  if (m_timer != nullptr) CloseHandle(m_timer);
  if (m_pin != nullptr) {
    m_pin->Orphan();
    m_pin->Release();
    m_pin = nullptr;
  }
  if (m_clock != nullptr) m_clock->Release();
  if (m_graph != nullptr) m_graph->Release();
  DeleteCriticalSection(&m_lock);
  MoonlightVcamObjectRemove();
}

STDMETHODIMP CVcamFilter::QueryInterface(REFIID riid, void** ppv) {
  if (ppv == nullptr) return E_POINTER;
  if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IPersist) ||
      IsEqualIID(riid, IID_IMediaFilter) || IsEqualIID(riid, IID_IBaseFilter)) {
    *ppv = static_cast<IBaseFilter*>(this);
  } else if (IsEqualIID(riid, IID_IAMFilterMiscFlags)) {
    *ppv = static_cast<IAMFilterMiscFlags*>(this);
  } else if (IsEqualIID(riid, IID_IPersistPropertyBag)) {
    *ppv = static_cast<IPersistPropertyBag*>(this);
  } else {
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  AddRef();
  return S_OK;
}

STDMETHODIMP_(ULONG) CVcamFilter::Release() {
  const ULONG ref = InterlockedDecrement(&m_ref);
  if (ref == 0) delete this;
  return ref;
}

STDMETHODIMP CVcamFilter::GetClassID(CLSID* clsid) {
  if (clsid == nullptr) return E_POINTER;
  *clsid = CLSID_MoonlightVcam;
  return S_OK;
}

STDMETHODIMP CVcamFilter::Stop() {
  StopThread();
  EnterCriticalSection(&m_lock);
  m_state = State_Stopped;
  LeaveCriticalSection(&m_lock);
  SetEvent(m_wake);
  if (m_pin != nullptr) m_pin->EndOfStream();
  return S_OK;
}

STDMETHODIMP CVcamFilter::Pause() {
  EnterCriticalSection(&m_lock);
  m_state = State_Paused;
  LeaveCriticalSection(&m_lock);
  SetEvent(m_wake);
  StartThread();
  return S_OK;
}

STDMETHODIMP CVcamFilter::Run(REFERENCE_TIME startTime) {
  EnterCriticalSection(&m_lock);
  m_state = State_Running;
  m_startTick = GetTickCount64();
  m_startTime = startTime;
  LeaveCriticalSection(&m_lock);
  SetEvent(m_wake);
  StartThread();
  return S_OK;
}

STDMETHODIMP CVcamFilter::GetState(DWORD timeoutMs, FILTER_STATE* state) {
  if (state == nullptr) return E_POINTER;
  (void)timeoutMs;
  EnterCriticalSection(&m_lock);
  *state = m_state;
  LeaveCriticalSection(&m_lock);
  return S_OK;
}

STDMETHODIMP CVcamFilter::SetSyncSource(IReferenceClock* clock) {
  EnterCriticalSection(&m_lock);
  if (m_clock != nullptr) m_clock->Release();
  m_clock = clock;
  if (m_clock != nullptr) m_clock->AddRef();
  LeaveCriticalSection(&m_lock);
  return S_OK;
}

STDMETHODIMP CVcamFilter::GetSyncSource(IReferenceClock** clock) {
  if (clock == nullptr) return E_POINTER;
  EnterCriticalSection(&m_lock);
  *clock = m_clock;
  if (*clock != nullptr) (*clock)->AddRef();
  LeaveCriticalSection(&m_lock);
  return S_OK;
}

STDMETHODIMP CVcamFilter::EnumPins(IEnumPins** pins) {
  if (pins == nullptr) return E_POINTER;
  HRESULT hr = S_OK;
  CEnumPins* enumerator =
      new (std::nothrow) CEnumPins(static_cast<IPin*>(m_pin), &hr);
  if (enumerator == nullptr) return E_OUTOFMEMORY;
  *pins = enumerator;
  return S_OK;
}

STDMETHODIMP CVcamFilter::FindPin(LPCWSTR id, IPin** pin) {
  if (id == nullptr || pin == nullptr) return E_POINTER;
  *pin = nullptr;
  if (wcscmp(id, L"Capture") != 0) return VFW_E_NOT_FOUND;
  *pin = static_cast<IPin*>(m_pin);
  (*pin)->AddRef();
  return S_OK;
}

STDMETHODIMP CVcamFilter::QueryFilterInfo(FILTER_INFO* info) {
  if (info == nullptr) return E_POINTER;
  wcsncpy_s(info->achName, m_name[0] != 0 ? m_name : kMoonlightVcamName,
            _TRUNCATE);
  EnterCriticalSection(&m_lock);
  info->pGraph = m_graph;
  if (info->pGraph != nullptr) info->pGraph->AddRef();
  LeaveCriticalSection(&m_lock);
  return S_OK;
}

STDMETHODIMP CVcamFilter::JoinFilterGraph(IFilterGraph* graph, LPCWSTR name) {
  EnterCriticalSection(&m_lock);
  if (m_graph != nullptr) m_graph->Release();
  m_graph = graph;
  if (m_graph != nullptr) m_graph->AddRef();
  if (name != nullptr) {
    wcsncpy_s(m_name, name, _TRUNCATE);
  } else {
    m_name[0] = 0;
  }
  LeaveCriticalSection(&m_lock);
  if (graph == nullptr) StopThread();
  return S_OK;
}

STDMETHODIMP CVcamFilter::QueryVendorInfo(LPWSTR* vendor) {
  if (vendor == nullptr) return E_POINTER;
  *vendor = nullptr;
  return E_NOTIMPL;
}

STDMETHODIMP CVcamFilter::Load(IPropertyBag* bag, IErrorLog* errorLog) {
  (void)errorLog;
  if (bag == nullptr) return E_POINTER;
  VARIANT value;
  VariantInit(&value);
  if (SUCCEEDED(bag->Read(L"FriendlyName", &value, nullptr))) {
    if (value.vt == VT_BSTR && value.bstrVal != nullptr) {
      EnterCriticalSection(&m_lock);
      wcsncpy_s(m_name, value.bstrVal, _TRUNCATE);
      LeaveCriticalSection(&m_lock);
    }
  }
  VariantClear(&value);
  return S_OK;
}

void CVcamFilter::StartThread() {
  EnterCriticalSection(&m_lock);
  const bool needed = m_thread == nullptr;
  // Cleared before the thread exists so it cannot observe a stale stop flag,
  // and the thread never depends on m_thread being assigned already.
  if (needed) m_threadStop = false;
  LeaveCriticalSection(&m_lock);
  if (!needed) return;

  HANDLE thread = CreateThread(nullptr, 0, &CVcamFilter::ThreadEntry, this, 0,
                               nullptr);
  if (thread == nullptr) {
    EnterCriticalSection(&m_lock);
    m_threadStop = true;
    LeaveCriticalSection(&m_lock);
    return;
  }
  EnterCriticalSection(&m_lock);
  m_thread = thread;
  LeaveCriticalSection(&m_lock);
}

void CVcamFilter::StopThread() {
  HANDLE thread = nullptr;
  EnterCriticalSection(&m_lock);
  m_threadStop = true;
  thread = m_thread;
  m_thread = nullptr;
  m_state = State_Stopped;
  LeaveCriticalSection(&m_lock);

  if (m_wake != nullptr) SetEvent(m_wake);
  if (thread != nullptr) {
    WaitForSingleObject(thread, 3000);
    CloseHandle(thread);
  }
}

DWORD WINAPI CVcamFilter::ThreadEntry(LPVOID context) {
  return static_cast<CVcamFilter*>(context)->ThreadProc();
}

DWORD CVcamFilter::ThreadProc() {
  int fps = 30;
  AM_MEDIA_TYPE mt;
  ZeroMemory(&mt, sizeof(mt));
  if (m_pin != nullptr && SUCCEEDED(m_pin->ConnectionMediaType(&mt)) &&
      mt.formattype == FORMAT_VideoInfo &&
      mt.cbFormat >= sizeof(VIDEOINFOHEADER)) {
    const VIDEOINFOHEADER* vih = (const VIDEOINFOHEADER*)mt.pbFormat;
    if (vih->AvgTimePerFrame > 0) {
      fps = (int)(10000000LL / vih->AvgTimePerFrame);
      if (fps < 1) fps = 1;
      if (fps > 60) fps = 60;
    }
  }
  FreeMediaType(mt);
  const DWORD intervalMs = (DWORD)(1000 / fps);
  const LONGLONG interval100ns = (LONGLONG)10000000 / fps;

  for (;;) {
    EnterCriticalSection(&m_lock);
    const FILTER_STATE state = m_state;
    const bool stopped = m_threadStop;
    LeaveCriticalSection(&m_lock);
    if (stopped || state == State_Stopped) break;

    DeliverFrame();

    // Paused delivers one preroll frame and waits for a state change; Run
    // paces at the negotiated interval but still wakes early on a change.
    if (state == State_Paused) {
      WaitForSingleObject(m_wake, INFINITE);
    } else if (m_timer != nullptr) {
      LARGE_INTEGER due;
      due.QuadPart = -interval100ns;
      if (SetWaitableTimer(m_timer, &due, 0, nullptr, nullptr, FALSE)) {
        HANDLE handles[2] = {m_wake, m_timer};
        WaitForMultipleObjects(2, handles, FALSE, INFINITE);
      } else {
        WaitForSingleObject(m_wake, intervalMs);
      }
    } else {
      WaitForSingleObject(m_wake, intervalMs);
    }
  }
  return 0;
}

REFERENCE_TIME CVcamFilter::StreamTime() {
  EnterCriticalSection(&m_lock);
  IReferenceClock* clock = m_clock;
  if (clock != nullptr) clock->AddRef();
  const REFERENCE_TIME startTime = m_startTime;
  const ULONGLONG startTick = m_startTick;
  LeaveCriticalSection(&m_lock);

  if (clock != nullptr) {
    REFERENCE_TIME now = 0;
    const HRESULT hr = clock->GetTime(&now);
    clock->Release();
    if (SUCCEEDED(hr)) return now - startTime;
  }
  return (REFERENCE_TIME)(GetTickCount64() - startTick) * 10000;
}

void CVcamFilter::FillPlaceholder(uint8_t* dst, int width, int height,
                                  int stride) {
  // A moving bar makes it obvious this is a live source and not a frozen
  // capture: users can see the camera is working before Studio starts.
  const int bar = (int)(m_frameCount % (uint64_t)(width > 0 ? width : 1));
  for (int y = 0; y < height; ++y) {
    uint8_t* row = dst + (size_t)y * stride;
    const int base = (y * 255) / (height > 0 ? height : 1);
    for (int x = 0; x < width; ++x) {
      const bool inBar = x >= bar - 12 && x <= bar + 12;
      row[x * 4 + 0] = (uint8_t)(inBar ? 200 : (40 + base / 3));
      row[x * 4 + 1] = (uint8_t)(inBar ? 200 : (30 + base / 5));
      row[x * 4 + 2] = (uint8_t)(inBar ? 200 : (70 + base / 2));
      row[x * 4 + 3] = 0xFF;
    }
  }
}

void CVcamFilter::DeliverFrame() {
  if (m_pin == nullptr) return;

  AM_MEDIA_TYPE mt;
  ZeroMemory(&mt, sizeof(mt));
  if (FAILED(m_pin->ConnectionMediaType(&mt))) return;

  int width = 0;
  int height = 0;
  int dstStride = 0;
  WORD bitCount = 0;
  DWORD compression = 0;
  REFERENCE_TIME frameDuration = 333333;
  bool valid = mt.formattype == FORMAT_VideoInfo &&
               mt.cbFormat >= sizeof(VIDEOINFOHEADER);
  if (valid) {
    const VIDEOINFOHEADER* vih = (const VIDEOINFOHEADER*)mt.pbFormat;
    width = vih->bmiHeader.biWidth;
    height = vih->bmiHeader.biHeight < 0 ? -vih->bmiHeader.biHeight
                                         : vih->bmiHeader.biHeight;
    bitCount = vih->bmiHeader.biBitCount;
    compression = vih->bmiHeader.biCompression;
    if (vih->AvgTimePerFrame > 0) frameDuration = vih->AvgTimePerFrame;
    dstStride = RowBytes(width, bitCount, compression);
    valid = width > 0 && height > 0;
  }
  // Everything needed is copied out of mt before it is freed.
  FreeMediaType(mt);
  if (!valid) return;

  IMemAllocator* allocator = nullptr;
  IMemInputPin* input = nullptr;
  EnterCriticalSection(&m_pin->m_lock);
  allocator = m_pin->m_allocator;
  if (allocator != nullptr) allocator->AddRef();
  input = m_pin->m_input;
  if (input != nullptr) input->AddRef();
  LeaveCriticalSection(&m_pin->m_lock);
  if (allocator == nullptr || input == nullptr) {
    if (allocator != nullptr) allocator->Release();
    if (input != nullptr) input->Release();
    return;
  }

  // Source frame: shared memory when Studio is writing, otherwise a
  // generated placeholder so the device never looks dead.
  int srcWidth = width;
  int srcHeight = height;
  int srcStride = width * 4;
  if (!m_reader.Read(&m_source, &srcWidth, &srcHeight, &srcStride)) {
    m_source.resize((size_t)width * 4 * (size_t)height);
    FillPlaceholder(m_source.data(), width, height, width * 4);
    srcWidth = width;
    srcHeight = height;
    srcStride = width * 4;
  }

  const long needed = (long)dstStride * height;
  IMediaSample* sample = nullptr;
  HRESULT hr = allocator->GetBuffer(&sample, nullptr, nullptr, 0);
  if (hr == VFW_E_NOT_COMMITTED) {
    allocator->Commit();
    hr = allocator->GetBuffer(&sample, nullptr, nullptr, 0);
  }
  if (SUCCEEDED(hr) && sample != nullptr) {
    BYTE* target = nullptr;
    if (SUCCEEDED(sample->GetPointer(&target)) && target != nullptr &&
        sample->GetSize() >= needed) {
      ConvertToOutput(m_source.data(), srcWidth, srcHeight, srcStride, target,
                      dstStride, width, height, bitCount, compression);
      sample->SetActualDataLength(needed);

      REFERENCE_TIME start = StreamTime();
      REFERENCE_TIME stop = start + frameDuration;
      sample->SetTime(&start, &stop);
      sample->SetSyncPoint(TRUE);
      hr = input->Receive(sample);
      if (hr == VFW_E_NOT_COMMITTED) {
        allocator->Commit();
        input->Receive(sample);
      }
    }
    sample->Release();
  }

  ++m_frameCount;
  allocator->Release();
  input->Release();
}

}  // namespace

// ---------------------------------------------------------------------------
// Factory
// ---------------------------------------------------------------------------

HRESULT MoonlightVcamCreateInstance(IUnknown* outer, REFIID riid, void** ppv) {
  if (ppv == nullptr) return E_POINTER;
  *ppv = nullptr;
  if (outer != nullptr) return CLASS_E_NOAGGREGATION;

  HRESULT hr = S_OK;
  CVcamFilter* filter = new (std::nothrow) CVcamFilter(outer, &hr);
  if (filter == nullptr) return E_OUTOFMEMORY;
  if (FAILED(hr)) {
    filter->Release();
    return hr;
  }
  hr = filter->QueryInterface(riid, ppv);
  filter->Release();
  return hr;
}
