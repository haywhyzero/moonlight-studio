// DirectShow probe for the Moonlight Studio virtual camera.
//
// Two modes:
//   vcam_probe list
//       Enumerate every video input device the way a real consumer does
//       (ICreateDevEnum + CLSID_VideoInputDeviceCategory) and print the
//       FriendlyName / CLSID / DevicePath properties, plus whether each
//       device can actually be instantiated.
//   vcam_probe grab <FriendlyName> [milliseconds] [width height]
//       Build a real capture graph (source -> SampleGrabber -> Null
//       Renderer), force the requested format, run for the given time and
//       report frames received and the observed frame size/format.
//
// This is a development/verification tool. It is not part of the shipped
// virtual camera.

#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <windows.h>
#include <dshow.h>

#include <stdio.h>
#include <string.h>

#include <string>

#pragma comment(lib, "strmiids.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "uuid.lib")

// qedit.h is not in current SDKs, so the grabber interfaces are declared here.
MIDL_INTERFACE("0579154A-2B53-4994-B0D0-E773148EFF85")
ISampleGrabberCB : public IUnknown {
 public:
  virtual HRESULT STDMETHODCALLTYPE SampleCB(double, IMediaSample*) = 0;
  virtual HRESULT STDMETHODCALLTYPE BufferCB(double, BYTE*, long) = 0;
};

MIDL_INTERFACE("6B652FFF-11FE-4FCE-92AD-0266B5D7C78F")
ISampleGrabber : public IUnknown {
 public:
  virtual HRESULT STDMETHODCALLTYPE SetOneShot(BOOL) = 0;
  virtual HRESULT STDMETHODCALLTYPE SetMediaType(const AM_MEDIA_TYPE*) = 0;
  virtual HRESULT STDMETHODCALLTYPE GetConnectedMediaType(AM_MEDIA_TYPE*) = 0;
  virtual HRESULT STDMETHODCALLTYPE SetBufferSamples(BOOL) = 0;
  virtual HRESULT STDMETHODCALLTYPE GetCurrentBuffer(long*, long*) = 0;
  virtual HRESULT STDMETHODCALLTYPE GetCurrentSample(IMediaSample**) = 0;
  virtual HRESULT STDMETHODCALLTYPE SetCallback(ISampleGrabberCB*, long) = 0;
};

static const CLSID kClsidSampleGrabber = {
    0xc1f400a0, 0x3f08, 0x11d3,
    {0x9f, 0x0b, 0x00, 0x60, 0x08, 0x03, 0x9e, 0x37}};
static const CLSID kClsidNullRenderer = {
    0xc1f400a4, 0x3f08, 0x11d3,
    {0x9f, 0x0b, 0x00, 0x60, 0x08, 0x03, 0x9e, 0x37}};

namespace {

void PrintHr(const char* what, HRESULT hr) {
  printf("  %-28s 0x%08lX\n", what, (unsigned long)hr);
}

// Reads a string property from the moniker's property bag.
std::wstring ReadBagString(IPropertyBag* bag, const wchar_t* name) {
  if (bag == nullptr) return std::wstring();
  VARIANT value;
  VariantInit(&value);
  std::wstring result;
  if (SUCCEEDED(bag->Read(name, &value, nullptr)) && value.vt == VT_BSTR &&
      value.bstrVal != nullptr) {
    result.assign(value.bstrVal, SysStringLen(value.bstrVal));
  }
  VariantClear(&value);
  return result;
}

std::string Narrow(const std::wstring& text) {
  if (text.empty()) return std::string();
  const int bytes = WideCharToMultiByte(CP_UTF8, 0, text.c_str(), -1, nullptr, 0,
                                        nullptr, nullptr);
  if (bytes <= 1) return std::string();
  std::string out((size_t)bytes - 1, '\0');
  WideCharToMultiByte(CP_UTF8, 0, text.c_str(), -1, &out[0], bytes, nullptr,
                      nullptr);
  return out;
}

int ListDevices() {
  ICreateDevEnum* devEnum = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_SystemDeviceEnum, nullptr,
                                CLSCTX_INPROC_SERVER, IID_ICreateDevEnum,
                                (void**)&devEnum);
  if (FAILED(hr)) {
    PrintHr("CoCreateInstance(DevEnum)", hr);
    return 1;
  }

  IEnumMoniker* enumMoniker = nullptr;
  hr = devEnum->CreateClassEnumerator(CLSID_VideoInputDeviceCategory,
                                      &enumMoniker, 0);
  devEnum->Release();
  if (hr == S_FALSE || enumMoniker == nullptr) {
    printf("No video input devices.\n");
    return 1;
  }
  if (FAILED(hr)) {
    PrintHr("CreateClassEnumerator", hr);
    return 1;
  }

  int index = 0;
  for (;;) {
    IMoniker* moniker = nullptr;
    ULONG fetched = 0;
    if (enumMoniker->Next(1, &moniker, &fetched) != S_OK || moniker == nullptr) {
      break;
    }
    ++index;

    IPropertyBag* bag = nullptr;
    moniker->BindToStorage(nullptr, nullptr, IID_IPropertyBag, (void**)&bag);
    const std::wstring name = ReadBagString(bag, L"FriendlyName");
    const std::wstring clsid = ReadBagString(bag, L"CLSID");
    const std::wstring path = ReadBagString(bag, L"DevicePath");
    if (bag != nullptr) bag->Release();

    printf("[%d] %s\n", index, Narrow(name).c_str());
    printf("    CLSID      : %s\n", Narrow(clsid).c_str());
    printf("    DevicePath : %s\n", Narrow(path).c_str());

    IBaseFilter* filter = nullptr;
    hr = moniker->BindToObject(nullptr, nullptr, IID_IBaseFilter,
                               (void**)&filter);
    printf("    instantiate: %s (0x%08lX)\n", SUCCEEDED(hr) ? "ok" : "FAILED",
           (unsigned long)hr);
    if (SUCCEEDED(hr) && filter != nullptr) {
      IEnumPins* pins = nullptr;
      if (SUCCEEDED(filter->EnumPins(&pins)) && pins != nullptr) {
        IPin* pin = nullptr;
        ULONG pinFetched = 0;
        int pinsSeen = 0;
        while (pins->Next(1, &pin, &pinFetched) == S_OK && pin != nullptr) {
          PIN_INFO info = {};
          if (SUCCEEDED(pin->QueryPinInfo(&info))) {
            printf("    pin %d      : %s (%s)\n", ++pinsSeen,
                   Narrow(info.achName).c_str(),
                   info.dir == PINDIR_OUTPUT ? "output" : "input");
            if (info.pFilter != nullptr) info.pFilter->Release();
          }
          pin->Release();
        }
        pins->Release();
      }
      filter->Release();
    }
    moniker->Release();
  }
  enumMoniker->Release();

  if (index == 0) printf("No video input devices.\n");
  return 0;
}

class FrameCounter : public ISampleGrabberCB {
 public:
  FrameCounter() : m_ref(1), m_frames(0), m_lastBytes(0) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, __uuidof(ISampleGrabberCB))) {
      *ppv = static_cast<ISampleGrabberCB*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  STDMETHODIMP_(ULONG) AddRef() override {
    return InterlockedIncrement(&m_ref);
  }
  STDMETHODIMP_(ULONG) Release() override {
    const ULONG ref = InterlockedDecrement(&m_ref);
    if (ref == 0) delete this;
    return ref;
  }

  STDMETHODIMP SampleCB(double, IMediaSample* sample) override {
    const LONG count = InterlockedIncrement(&m_frames);
    if (sample != nullptr) {
      InterlockedExchange(&m_lastBytes, (LONG)sample->GetActualDataLength());
      if (count <= 5) {
        REFERENCE_TIME start = 0;
        REFERENCE_TIME stop = 0;
        const HRESULT hr = sample->GetTime(&start, &stop);
        m_start[count - 1] = start;
        m_stop[count - 1] = stop;
        m_hr[count - 1] = (long)hr;
        InterlockedIncrement(&m_recorded);
      }
    }
    return S_OK;
  }

  void PrintSamples() const {
    const LONG recorded = m_recorded;
    for (LONG i = 0; i < recorded && i < 5; ++i) {
      printf("  sample %ld: GetTime=0x%08lX start=%lld stop=%lld\n", i + 1,
             (unsigned long)m_hr[i], (long long)m_start[i],
             (long long)m_stop[i]);
    }
  }

  STDMETHODIMP BufferCB(double, BYTE*, long size) override {
    InterlockedIncrement(&m_frames);
    InterlockedExchange(&m_lastBytes, size);
    return S_OK;
  }

  LONG Frames() const { return m_frames; }
  LONG LastBytes() const { return m_lastBytes; }

 private:
  LONG m_ref;
  volatile LONG m_frames;
  volatile LONG m_lastBytes;
  volatile LONG m_recorded = 0;
  REFERENCE_TIME m_start[5] = {};
  REFERENCE_TIME m_stop[5] = {};
  long m_hr[5] = {};
};

// Looks up a video input device by FriendlyName. Returns a referenced filter
// or nullptr.
IBaseFilter* OpenDevice(const wchar_t* targetName) {
  ICreateDevEnum* devEnum = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_SystemDeviceEnum, nullptr,
                                CLSCTX_INPROC_SERVER, IID_ICreateDevEnum,
                                (void**)&devEnum);
  if (FAILED(hr)) return nullptr;

  IEnumMoniker* enumMoniker = nullptr;
  hr = devEnum->CreateClassEnumerator(CLSID_VideoInputDeviceCategory,
                                      &enumMoniker, 0);
  devEnum->Release();
  if (hr != S_OK || enumMoniker == nullptr) return nullptr;

  IBaseFilter* source = nullptr;
  for (;;) {
    IMoniker* moniker = nullptr;
    ULONG fetched = 0;
    if (enumMoniker->Next(1, &moniker, &fetched) != S_OK || moniker == nullptr) {
      break;
    }
    IPropertyBag* bag = nullptr;
    moniker->BindToStorage(nullptr, nullptr, IID_IPropertyBag, (void**)&bag);
    const std::wstring name = ReadBagString(bag, L"FriendlyName");
    if (bag != nullptr) bag->Release();

    if (_wcsicmp(name.c_str(), targetName) == 0) {
      moniker->BindToObject(nullptr, nullptr, IID_IBaseFilter, (void**)&source);
      moniker->Release();
      break;
    }
    moniker->Release();
  }
  enumMoniker->Release();
  return source;
}

// Finds the first output pin exposing IAMStreamConfig.
IAMStreamConfig* FindStreamConfig(IBaseFilter* filter, IPin** foundPin) {
  if (foundPin != nullptr) *foundPin = nullptr;
  IEnumPins* pins = nullptr;
  if (filter == nullptr || FAILED(filter->EnumPins(&pins)) || pins == nullptr) {
    return nullptr;
  }
  IAMStreamConfig* config = nullptr;
  IPin* pin = nullptr;
  ULONG fetched = 0;
  while (pins->Next(1, &pin, &fetched) == S_OK && pin != nullptr) {
    PIN_DIRECTION dir;
    if (SUCCEEDED(pin->QueryDirection(&dir)) && dir == PINDIR_OUTPUT &&
        SUCCEEDED(pin->QueryInterface(IID_IAMStreamConfig, (void**)&config)) &&
        config != nullptr) {
      if (foundPin != nullptr) *foundPin = pin;
      break;
    }
    pin->Release();
    pin = nullptr;
  }
  pins->Release();
  return config;
}

int Caps(const wchar_t* targetName) {
  IBaseFilter* source = OpenDevice(targetName);
  if (source == nullptr) {
    printf("Device not found: %s\n", Narrow(targetName).c_str());
    return 1;
  }
  IPin* pin = nullptr;
  IAMStreamConfig* config = FindStreamConfig(source, &pin);
  if (config == nullptr) {
    printf("No IAMStreamConfig pin.\n");
    source->Release();
    return 1;
  }

  int count = 0;
  int size = 0;
  HRESULT hr = config->GetNumberOfCapabilities(&count, &size);
  printf("capabilities: %d (struct %d bytes), hr=0x%08lX\n", count, size,
         (unsigned long)hr);
  if (SUCCEEDED(hr) && size > 0) {
    BYTE* caps = new BYTE[size];
    for (int i = 0; i < count; ++i) {
      AM_MEDIA_TYPE* mt = nullptr;
      hr = config->GetStreamCaps(i, &mt, caps);
      if (FAILED(hr) || mt == nullptr) {
        printf("  [%d] GetStreamCaps=0x%08lX\n", i, (unsigned long)hr);
        continue;
      }
      const char* subtype = "?";
      if (IsEqualGUID(mt->subtype, MEDIASUBTYPE_RGB32)) subtype = "RGB32";
      else if (IsEqualGUID(mt->subtype, MEDIASUBTYPE_RGB24)) subtype = "RGB24";
      else if (IsEqualGUID(mt->subtype, MEDIASUBTYPE_YUY2)) subtype = "YUY2";
      if (mt->formattype == FORMAT_VideoInfo) {
        const VIDEOINFOHEADER* vih = (const VIDEOINFOHEADER*)mt->pbFormat;
        printf("  [%2d] %s %dx%d bitCount=%u avgFrame=%lld\n", i, subtype,
               vih->bmiHeader.biWidth, vih->bmiHeader.biHeight,
               vih->bmiHeader.biBitCount,
               (long long)vih->AvgTimePerFrame);
      }
      if (mt->pbFormat != nullptr) CoTaskMemFree(mt->pbFormat);
      CoTaskMemFree(mt);
    }
    delete[] caps;
  }
  config->Release();
  if (pin != nullptr) pin->Release();
  source->Release();
  return 0;
}

int Grab(const wchar_t* targetName, int milliseconds, int width, int height) {
  IBaseFilter* source = OpenDevice(targetName);
  if (source == nullptr) {
    printf("Device not found: %s\n", Narrow(targetName).c_str());
    return 1;
  }
  HRESULT hr = S_OK;

  IGraphBuilder* graph = nullptr;
  ICaptureGraphBuilder2* builder = nullptr;
  IBaseFilter* grabber = nullptr;
  IBaseFilter* renderer = nullptr;
  ISampleGrabber* grabberIface = nullptr;
  FrameCounter* counter = nullptr;

  hr = CoCreateInstance(CLSID_FilterGraph, nullptr, CLSCTX_INPROC_SERVER,
                        IID_IGraphBuilder, (void**)&graph);
  if (SUCCEEDED(hr)) {
    hr = CoCreateInstance(CLSID_CaptureGraphBuilder2, nullptr,
                          CLSCTX_INPROC_SERVER, IID_ICaptureGraphBuilder2,
                          (void**)&builder);
  }
  if (SUCCEEDED(hr)) hr = builder->SetFiltergraph(graph);
  if (SUCCEEDED(hr)) {
    hr = CoCreateInstance(kClsidSampleGrabber, nullptr, CLSCTX_INPROC_SERVER,
                          IID_IBaseFilter, (void**)&grabber);
  }
  if (SUCCEEDED(hr)) {
    hr = CoCreateInstance(kClsidNullRenderer, nullptr, CLSCTX_INPROC_SERVER,
                          IID_IBaseFilter, (void**)&renderer);
  }
  if (SUCCEEDED(hr)) hr = graph->AddFilter(source, L"Source");
  if (SUCCEEDED(hr)) hr = graph->AddFilter(grabber, L"Grabber");
  if (SUCCEEDED(hr)) hr = graph->AddFilter(renderer, L"Renderer");
  if (SUCCEEDED(hr)) {
    grabber->QueryInterface(__uuidof(ISampleGrabber), (void**)&grabberIface);
    hr = grabberIface != nullptr ? S_OK : E_NOINTERFACE;
  }
  if (SUCCEEDED(hr)) {
    AM_MEDIA_TYPE wanted;
    ZeroMemory(&wanted, sizeof(wanted));
    wanted.majortype = MEDIATYPE_Video;
    wanted.subtype = MEDIASUBTYPE_RGB32;
    wanted.formattype = FORMAT_VideoInfo;
    hr = grabberIface->SetMediaType(&wanted);
  }
  if (SUCCEEDED(hr)) {
    // Force the source format before connecting.
    IPin* configPin = nullptr;
    IAMStreamConfig* config = FindStreamConfig(source, &configPin);

    if (config != nullptr) {
      int count = 0;
      int size = 0;
      bool set = false;
      if (SUCCEEDED(config->GetNumberOfCapabilities(&count, &size))) {
        BYTE* caps = new BYTE[size];
        for (int i = 0; i < count; ++i) {
          AM_MEDIA_TYPE* mt = nullptr;
          if (FAILED(config->GetStreamCaps(i, &mt, caps))) continue;
          if (mt->formattype == FORMAT_VideoInfo &&
              IsEqualGUID(mt->subtype, MEDIASUBTYPE_RGB32)) {
            VIDEOINFOHEADER* vih = (VIDEOINFOHEADER*)mt->pbFormat;
            if ((width <= 0 || vih->bmiHeader.biWidth == width) &&
                (height <= 0 || vih->bmiHeader.biHeight == height)) {
              hr = config->SetFormat(mt);
              set = SUCCEEDED(hr);
              printf("Format requested: %dx%d RGB32 -> 0x%08lX\n",
                     vih->bmiHeader.biWidth, vih->bmiHeader.biHeight,
                     (unsigned long)hr);
            }
          }
          if (mt->pbFormat != nullptr) CoTaskMemFree(mt->pbFormat);
          CoTaskMemFree(mt);
          if (set) break;
        }
        delete[] caps;
      }
      config->Release();
    }
    if (configPin != nullptr) configPin->Release();
  }
  if (SUCCEEDED(hr)) {
    // The grabber is the renderer here: nothing downstream can block the
    // source, so this measures the source's own pacing.
    hr = builder->RenderStream(&PIN_CATEGORY_CAPTURE, &MEDIATYPE_Video,
                               source, grabber, nullptr);
  }
  if (SUCCEEDED(hr)) {
    counter = new FrameCounter();
    hr = grabberIface->SetCallback(counter, 1);  // 1 = SampleCB
  }

  if (SUCCEEDED(hr)) {
    AM_MEDIA_TYPE connected;
    ZeroMemory(&connected, sizeof(connected));
    if (SUCCEEDED(grabberIface->GetConnectedMediaType(&connected)) &&
        connected.formattype == FORMAT_VideoInfo) {
      const VIDEOINFOHEADER* vih = (const VIDEOINFOHEADER*)connected.pbFormat;
      printf("Connected: %dx%d bitCount=%u compression=0x%08lX\n",
             vih->bmiHeader.biWidth, vih->bmiHeader.biHeight,
             vih->bmiHeader.biBitCount,
             (unsigned long)vih->bmiHeader.biCompression);
      if (connected.pbFormat != nullptr) CoTaskMemFree(connected.pbFormat);
    }

    IMediaControl* control = nullptr;
    graph->QueryInterface(IID_IMediaControl, (void**)&control);
    if (control != nullptr) {
      hr = control->Run();
      printf("Run: 0x%08lX\n", (unsigned long)hr);
      if (SUCCEEDED(hr)) {
        Sleep((DWORD)(milliseconds > 0 ? milliseconds : 3000));
        const LONG frames = counter->Frames();
        printf("Frames in %d ms: %ld\n", milliseconds, frames);
        counter->PrintSamples();
      }
      control->Stop();
      control->Release();
    }
  } else {
    printf("Graph build failed: 0x%08lX\n", (unsigned long)hr);
  }

  if (counter != nullptr) {
    grabberIface->SetCallback(nullptr, 0);
    counter->Release();
  }
  if (grabberIface != nullptr) grabberIface->Release();
  if (renderer != nullptr) renderer->Release();
  if (grabber != nullptr) grabber->Release();
  if (builder != nullptr) builder->Release();
  if (graph != nullptr) graph->Release();
  source->Release();
  return SUCCEEDED(hr) ? 0 : 1;
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
  // Unbuffered so a crash inside COM/device creation still shows how far the
  // probe got.
  setvbuf(stdout, nullptr, _IONBF, 0);
  const HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  if (FAILED(init)) {
    PrintHr("CoInitializeEx", init);
    return 1;
  }

  int result = 1;
  if (argc < 2) {
    printf("usage: vcam_probe list | caps <FriendlyName> |");
    printf(" grab <FriendlyName> [ms] [w h]\n");
  } else if (_wcsicmp(argv[1], L"list") == 0) {
    result = ListDevices();
  } else if (_wcsicmp(argv[1], L"caps") == 0 && argc >= 3) {
    result = Caps(argv[2]);
  } else if (_wcsicmp(argv[1], L"grab") == 0 && argc >= 3) {
    const int ms = argc >= 4 ? _wtoi(argv[3]) : 3000;
    const int width = argc >= 5 ? _wtoi(argv[4]) : 0;
    const int height = argc >= 6 ? _wtoi(argv[5]) : 0;
    result = Grab(argv[2], ms, width, height);
  } else {
    printf("unknown command\n");
  }

  CoUninitialize();
  return result;
}
