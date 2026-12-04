// Moonlight Studio virtual camera - DLL exports and registration.
//
// Registration uses IFilterMapper2 rather than hand-written registry values,
// so the device instance entry and its REGFILTER2 FilterData blob are exactly
// what DirectShow expects. Non-elevated registration lands in
// HKCU\Software\Classes (visible to the current user only); an elevated
// registration lands in HKLM and is visible to everyone.

#ifndef NOMINMAX
#define NOMINMAX
#endif

#include "vcam_filter.h"

#include <olectl.h>
#include <strmif.h>

#include <string>

#pragma comment(lib, "strmiids.lib")
#pragma comment(lib, "quartz.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "uuid.lib")

namespace {

HINSTANCE g_instance = nullptr;
LONG g_objects = 0;
LONG g_locks = 0;

const wchar_t kInstanceName[] = L"MoonlightStudioCamera";
const wchar_t kInstanceGuid[] = L"{5D1B9C2E-7A44-4F68-8B3D-1C9E5A2F7D40}";
const wchar_t kClsidKey[] =
    L"Software\\Classes\\CLSID\\{8F2C4A51-3D7B-4C1E-9A55-2B7E104D8C61}";
const wchar_t kCategoryKey[] =
    L"Software\\Classes\\CLSID\\{860BB310-5D01-11D0-BD3B-00A0C911CE86}";

bool IsProcessElevated() {
  HANDLE token = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
  TOKEN_ELEVATION elevation = {};
  DWORD size = sizeof(elevation);
  const bool ok =
      GetTokenInformation(token, TokenElevation, &elevation, size, &size) != 0 &&
      elevation.TokenIsElevated != 0;
  CloseHandle(token);
  return ok;
}

HKEY RegistryRoot() { return IsProcessElevated() ? HKEY_LOCAL_MACHINE
                                                 : HKEY_CURRENT_USER; }

HRESULT WriteString(HKEY root, const wchar_t* subkey, const wchar_t* name,
                    const wchar_t* value) {
  HKEY key = nullptr;
  const LONG opened =
      RegCreateKeyExW(root, subkey, 0, nullptr, 0, KEY_WRITE | KEY_WOW64_64KEY,
                      nullptr, &key, nullptr);
  if (opened != ERROR_SUCCESS) return HRESULT_FROM_WIN32(opened);

  const LONG written = RegSetValueExW(
      key, name, 0, REG_SZ, (const BYTE*)value,
      (DWORD)((wcslen(value) + 1) * sizeof(wchar_t)));
  RegCloseKey(key);
  return HRESULT_FROM_WIN32(written);
}

std::wstring ModulePath() {
  wchar_t buffer[MAX_PATH * 2] = {};
  const DWORD length =
      GetModuleFileNameW(g_instance, buffer, (DWORD)(sizeof(buffer) /
                                                     sizeof(buffer[0])));
  return std::wstring(buffer, length);
}

HRESULT RegisterComServer(HKEY root) {
  HRESULT hr = WriteString(root, kClsidKey, nullptr, kMoonlightVcamName);
  if (FAILED(hr)) return hr;

  const std::wstring inproc =
      std::wstring(kClsidKey) + L"\\InprocServer32";
  hr = WriteString(root, inproc.c_str(), nullptr, ModulePath().c_str());
  if (FAILED(hr)) return hr;
  hr = WriteString(root, inproc.c_str(), L"ThreadingModel", L"Both");
  if (FAILED(hr)) return hr;

  const std::wstring instance = std::wstring(kClsidKey) + L"\\Instance";
  hr = WriteString(root, instance.c_str(), nullptr, kMoonlightVcamName);
  if (FAILED(hr)) return hr;
  return WriteString(root, instance.c_str(), L"CLSID",
                     L"{8F2C4A51-3D7B-4C1E-9A55-2B7E104D8C61}");
}

HRESULT RegisterDeviceCategory() {
  IFilterMapper2* mapper = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_FilterMapper2, nullptr,
                                CLSCTX_INPROC_SERVER, IID_IFilterMapper2,
                                (void**)&mapper);
  if (FAILED(hr)) return hr;

  REGPINTYPES types[3] = {
      {&MEDIATYPE_Video, &MEDIASUBTYPE_RGB32},
      {&MEDIATYPE_Video, &MEDIASUBTYPE_RGB24},
      {&MEDIATYPE_Video, &MEDIASUBTYPE_YUY2},
  };

  REGFILTERPINS2 pin = {};
  pin.dwFlags = REG_PINFLAG_B_OUTPUT;
  pin.cInstances = 1;
  pin.nMediaTypes = 3;
  pin.lpMediaType = types;
  pin.clsPinCategory = &PIN_CATEGORY_CAPTURE;

  REGFILTER2 filter = {};
  filter.dwVersion = 2;
  filter.dwMerit = MERIT_DO_NOT_USE;
  filter.cPins2 = 1;
  filter.rgPins2 = &pin;

  hr = mapper->RegisterFilter(CLSID_MoonlightVcam, kMoonlightVcamName, nullptr,
                              &CLSID_VideoInputDeviceCategory, kInstanceName,
                              &filter);
  mapper->Release();
  return hr;
}

HRESULT UnregisterDeviceCategory() {
  IFilterMapper2* mapper = nullptr;
  HRESULT hr = CoCreateInstance(CLSID_FilterMapper2, nullptr,
                                CLSCTX_INPROC_SERVER, IID_IFilterMapper2,
                                (void**)&mapper);
  if (SUCCEEDED(hr)) {
    mapper->UnregisterFilter(&CLSID_VideoInputDeviceCategory, kInstanceName,
                             CLSID_MoonlightVcam);
    mapper->Release();
  }
  return hr;
}

// Non-elevated registration cannot use IFilterMapper2 (it writes through
// HKCR, which needs administrator rights), so the device instance key is
// written directly under HKCU\Software\Classes. That is the merged HKCR view
// for the current user, and it is enough for ICreateDevEnum consumers: the
// enumerator reads FriendlyName/CLSID/DevicePath from the instance key.
HRESULT RegisterDeviceCategoryPerUser() {
  const std::wstring instance =
      std::wstring(kCategoryKey) + L"\\Instance\\" + kInstanceGuid;
  HRESULT hr = WriteString(HKEY_CURRENT_USER, instance.c_str(), L"FriendlyName",
                           kMoonlightVcamName);
  if (FAILED(hr)) return hr;
  hr = WriteString(HKEY_CURRENT_USER, instance.c_str(), L"CLSID",
                   L"{8F2C4A51-3D7B-4C1E-9A55-2B7E104D8C61}");
  if (FAILED(hr)) return hr;
  return WriteString(HKEY_CURRENT_USER, instance.c_str(), L"DevicePath",
                     kInstanceGuid);
}

HRESULT UnregisterDeviceCategoryPerUser() {
  const std::wstring instance =
      std::wstring(kCategoryKey) + L"\\Instance\\" + kInstanceGuid;
  const LONG status = RegDeleteTreeW(HKEY_CURRENT_USER, instance.c_str());
  if (status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND) return S_OK;
  return HRESULT_FROM_WIN32(status);
}

HRESULT DeleteComServer(HKEY root) {
  const LONG status =
      RegDeleteTreeW(root, kClsidKey);
  if (status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND) return S_OK;
  return HRESULT_FROM_WIN32(status);
}

class CVcamClassFactory : public IClassFactory {
 public:
  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) return E_POINTER;
    if (IsEqualIID(riid, IID_IUnknown) || IsEqualIID(riid, IID_IClassFactory)) {
      *ppv = static_cast<IClassFactory*>(this);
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

  STDMETHODIMP CreateInstance(IUnknown* outer, REFIID riid, void** ppv) override {
    return MoonlightVcamCreateInstance(outer, riid, ppv);
  }

  STDMETHODIMP LockServer(BOOL lock) override {
    MoonlightVcamLockModule(lock != FALSE);
    return S_OK;
  }

 private:
  LONG m_ref = 1;
};

}  // namespace

void MoonlightVcamLockModule(bool lock) {
  if (lock) {
    InterlockedIncrement(&g_locks);
  } else {
    InterlockedDecrement(&g_locks);
  }
}

void MoonlightVcamObjectAdd() { InterlockedIncrement(&g_objects); }
void MoonlightVcamObjectRemove() { InterlockedDecrement(&g_objects); }

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID) {
  if (reason == DLL_PROCESS_ATTACH) {
    g_instance = instance;
    DisableThreadLibraryCalls(instance);
  }
  return TRUE;
}

// Exported through vcam.def so the linker sees one linkage for each entry
// point (declaring __declspec(dllexport) here conflicts with the header's
// DllGetClassObject prototype).
extern "C" HRESULT STDAPICALLTYPE DllGetClassObject(
    REFCLSID clsid, REFIID riid, void** ppv) {
  if (ppv == nullptr) return E_POINTER;
  *ppv = nullptr;
  if (!IsEqualCLSID(clsid, CLSID_MoonlightVcam)) return CLASS_E_CLASSNOTAVAILABLE;

  CVcamClassFactory* factory = new (std::nothrow) CVcamClassFactory();
  if (factory == nullptr) return E_OUTOFMEMORY;
  const HRESULT hr = factory->QueryInterface(riid, ppv);
  factory->Release();
  return hr;
}

extern "C" HRESULT STDAPICALLTYPE DllCanUnloadNow() {
  if (g_objects == 0 && g_locks == 0) return S_OK;
  return S_FALSE;
}

extern "C" HRESULT STDAPICALLTYPE DllRegisterServer() {
  const HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  const bool elevated = IsProcessElevated();
  const HKEY root = RegistryRoot();

  const HRESULT comHr = RegisterComServer(root);
  HRESULT deviceHr = E_FAIL;
  if (SUCCEEDED(comHr)) {
    deviceHr = elevated ? RegisterDeviceCategory()
                        : RegisterDeviceCategoryPerUser();
  }

  if (FAILED(comHr) || FAILED(deviceHr)) {
    if (SUCCEEDED(init)) CoUninitialize();
    // Leave nothing half-registered.
    DllUnregisterServer();
    return FAILED(comHr) ? comHr : deviceHr;
  }
  if (SUCCEEDED(init)) CoUninitialize();
  return S_OK;
}

extern "C" HRESULT STDAPICALLTYPE DllUnregisterServer() {
  const HRESULT init = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  if (IsProcessElevated()) {
    UnregisterDeviceCategory();
    DeleteComServer(HKEY_LOCAL_MACHINE);
  }
  UnregisterDeviceCategoryPerUser();
  DeleteComServer(HKEY_CURRENT_USER);
  if (SUCCEEDED(init)) CoUninitialize();
  g_objects = 0;
  return S_OK;
}
