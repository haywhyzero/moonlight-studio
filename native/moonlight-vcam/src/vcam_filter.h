// Moonlight Studio virtual camera - DirectShow source filter.
//
// Implemented directly against the Windows SDK DirectShow interfaces; the
// Microsoft DirectShow base classes (streams.h/streams.cpp) are deliberately
// not used, so this directory contains no third-party source.

#ifndef MOONLIGHT_VCAM_FILTER_H
#define MOONLIGHT_VCAM_FILTER_H

#include <windows.h>
#include <dshow.h>

// The filter itself.
extern const CLSID CLSID_MoonlightVcam;

// Stable identifier used for the DirectShow device instance key. It must not
// change between releases or previously selected cameras break.
extern const GUID GUID_MoonlightVcamInstance;

extern const wchar_t kMoonlightVcamName[];

// Creates the filter. `outer` must be NULL (no aggregation support).
HRESULT MoonlightVcamCreateInstance(IUnknown* outer, REFIID riid, void** ppv);

// Keeps the DLL loaded while COM objects or the class factory are alive.
void MoonlightVcamLockModule(bool lock);

// Object counting for DllCanUnloadNow; called from the filter's lifetime.
void MoonlightVcamObjectAdd();
void MoonlightVcamObjectRemove();

#endif  // MOONLIGHT_VCAM_FILTER_H
