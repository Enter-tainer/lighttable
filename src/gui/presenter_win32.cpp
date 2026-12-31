/*
    This file is part of darktable,
    Copyright (C) 2026 darktable developers.

    darktable is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    darktable is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with darktable.  If not, see <http://www.gnu.org/licenses/>.
*/

/*
 * the Windows platform of the layered presenter backend. when Windows HDR
 * or Windows 11 Automatic Color Management (Advanced Color) is enabled on
 * the monitor showing the toplevel window, the platform presents two
 * DirectComposition visuals above GTK3's GDI surface (which take no Win32
 * input):
 *   - image layer: RGBA16F swapchain tagged scRGB
 *     (DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709, linear Rec.709 where
 *     1.0 == 80 nits, signed values carrying full BT.2020 gamut and HDR
 *     highlights scaled by sdr_white_nits / 80.0)
 *   - foreground layer: BGRA8 premultiplied sRGB swapchain carrying
 *     overlays, masks, crop guides, and replayed GTK3 popovers/toasts
 *
 * when Advanced Color is off (plain SDR monitor with a WCS ICC profile),
 * native() returns FALSE so darktable stays on its Cairo + WCS backend.
 * see dev-doc/display_presentation.md.
 */

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <windows.h>
#include <d3d11.h>
#include <dxgi1_6.h>
#include <dcomp.h>

#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

#include "common/darktable.h"

extern "C" {
#include "gui/presenter_layers.h"
#include <gdk/gdkwin32.h>
}

// ITU-R BT.2020 (D65) linear RGB -> ITU-R BT.709 / scRGB (D65) linear RGB
static constexpr float kRec2020ToRec709[3][3] = {
  {  1.6604910f, -0.5876411f, -0.0728499f },
  { -0.1245505f,  1.1328999f, -0.0083494f },
  { -0.0181508f, -0.1005789f,  1.1187297f },
};

template <typename T>
static inline void _safe_release(T *&p)
{
  if(p)
  {
    p->Release();
    p = nullptr;
  }
}

typedef struct _monitor_state_t
{
  HMONITOR monitor;
  gboolean advanced_color;
  gboolean hdr_active;
  float sdr_white_nits;
  float max_nits;
  float headroom;
} _monitor_state_t;

typedef struct _layer_t
{
  IDCompositionVisual *visual;
  IDCompositionScaleTransform *scale_transform;
  IDXGISwapChain1 *swapchain;
  ID3D11Texture2D *staging[2];
  int next_slot;
  int reserved;
  gboolean mapped;
  gboolean is_image;
  size_t stride;
  int width;
  int height;
} _layer_t;

typedef struct _widget_t
{
  _layer_t image;
  _layer_t foreground;
  dt_presenter_layers_t layers;
  gboolean attached;
} _widget_t;

struct _win32_transport_t;

typedef struct _win32_platform_t
{
  dt_presenter_platform_t platform;
  dt_presenter_window_t *window;
  GtkWidget *toplevel;
  GdkWindow *gdk_window;
  HWND hwnd;
  gulong configure_handler;
  uint32_t generation;
  _monitor_state_t mon;
  struct _win32_transport_t *transport;
} _win32_platform_t;

typedef struct _win32_transport_t
{
  dt_presenter_transport_t transport;
  _win32_platform_t *p;
  ID3D11Device *device;
  ID3D11DeviceContext *context;
  IDXGIFactory2 *factory;
  IDCompositionDevice *dcomp;
  IDCompositionTarget *target;
  IDCompositionVisual *root;
  GdkFrameClock *clock;
  gulong paint_handler;
  float headroom;
  GList *widgets;
  gboolean device_lost;
} _win32_transport_t;

/* monitor & HDR / ACM detection */

static _monitor_state_t _query_monitor(HWND hwnd)
{
  _monitor_state_t st = {};
  st.sdr_white_nits = 80.0f;
  st.max_nits = 80.0f;
  st.headroom = 1.0f;

  HMONITOR hmon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  st.monitor = hmon;
  if(!hmon) return st;

  MONITORINFOEXW mi = {};
  mi.cbSize = sizeof(mi);
  const bool have_mi = GetMonitorInfoW(hmon, &mi) != 0;

  // 1. Query DisplayConfig for Advanced Color (HDR / Win11 ACM) and SDR white level
  if(have_mi)
  {
    UINT32 num_paths = 0, num_modes = 0;
    if(GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &num_paths, &num_modes) == ERROR_SUCCESS
       && num_paths > 0)
    {
      std::vector<DISPLAYCONFIG_PATH_INFO> paths(num_paths);
      std::vector<DISPLAYCONFIG_MODE_INFO> modes(num_modes);
      if(QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &num_paths, paths.data(),
                            &num_modes, modes.data(), nullptr) == ERROR_SUCCESS)
      {
        for(UINT32 i = 0; i < num_paths; i++)
        {
          DISPLAYCONFIG_SOURCE_DEVICE_NAME src_name = {};
          src_name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
          src_name.header.size = sizeof(src_name);
          src_name.header.adapterId = paths[i].sourceInfo.adapterId;
          src_name.header.id = paths[i].sourceInfo.id;
          if(DisplayConfigGetDeviceInfo(&src_name.header) != ERROR_SUCCESS) continue;
          if(wcscmp(src_name.viewGdiDeviceName, mi.szDevice) != 0) continue;

          DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO aci = {};
          aci.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO;
          aci.header.size = sizeof(aci);
          aci.header.adapterId = paths[i].targetInfo.adapterId;
          aci.header.id = paths[i].targetInfo.id;
          if(DisplayConfigGetDeviceInfo(&aci.header) == ERROR_SUCCESS)
          {
            st.advanced_color = aci.advancedColorEnabled ? TRUE : FALSE;
            if(aci.advancedColorEnabled && !aci.wideColorEnforced)
              st.hdr_active = TRUE;
          }

          DISPLAYCONFIG_SDR_WHITE_LEVEL sdr = {};
          sdr.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL;
          sdr.header.size = sizeof(sdr);
          sdr.header.adapterId = paths[i].targetInfo.adapterId;
          sdr.header.id = paths[i].targetInfo.id;
          if(DisplayConfigGetDeviceInfo(&sdr.header) == ERROR_SUCCESS && sdr.SDRWhiteLevel > 0)
          {
            const float nits = (static_cast<float>(sdr.SDRWhiteLevel) * 80.0f) / 1000.0f;
            st.sdr_white_nits = CLAMP(nits, 80.0f, 1000.0f);
          }
          break;
        }
      }
    }
  }

  // 2. Query IDXGIOutput6 for live HDR color space and peak luminance
  IDXGIFactory1 *factory = nullptr;
  if(SUCCEEDED(CreateDXGIFactory1(__uuidof(IDXGIFactory1), reinterpret_cast<void **>(&factory))) && factory)
  {
    IDXGIAdapter1 *adapter = nullptr;
    bool found = false;
    for(UINT a = 0; !found && factory->EnumAdapters1(a, &adapter) != DXGI_ERROR_NOT_FOUND; a++)
    {
      IDXGIOutput *output = nullptr;
      for(UINT o = 0; !found && adapter->EnumOutputs(o, &output) != DXGI_ERROR_NOT_FOUND; o++)
      {
        IDXGIOutput6 *output6 = nullptr;
        if(SUCCEEDED(output->QueryInterface(__uuidof(IDXGIOutput6), reinterpret_cast<void **>(&output6)))
           && output6)
        {
          DXGI_OUTPUT_DESC1 desc1 = {};
          if(SUCCEEDED(output6->GetDesc1(&desc1)) && desc1.Monitor == hmon)
          {
            found = true;
            if(desc1.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020)
            {
              st.hdr_active = TRUE;
              st.advanced_color = TRUE;
            }
            const float peak = desc1.MaxLuminance > 0.0f ? desc1.MaxLuminance : desc1.MaxFullFrameLuminance;
            if(peak > 0.0f) st.max_nits = peak;
          }
          output6->Release();
        }
        output->Release();
      }
      adapter->Release();
    }
    factory->Release();
  }

  if(st.hdr_active)
  {
    if(st.max_nits < st.sdr_white_nits) st.max_nits = st.sdr_white_nits;
    st.headroom = fmaxf(1.0f, st.max_nits / st.sdr_white_nits);
  }
  else
  {
    st.max_nits = st.sdr_white_nits;
    st.headroom = 1.0f;
  }

  return st;
}

static void _report_headroom(_win32_platform_t *p)
{
  const dt_presenter_headroom_t report = {
    .value = p->mon.headroom,
    .ceiling = p->mon.headroom,
    .generation = p->generation,
  };
  dt_print(DT_DEBUG_CONTROL | DT_DEBUG_VERBOSE,
           "[presenter win32] %s window: ac=%d hdr=%d sdr=%.1f nits max=%.1f nits headroom=%.4f gen=%u",
           p->window->kind == DT_COLORSPACE_DISPLAY ? "main" : "second",
           p->mon.advanced_color, p->mon.hdr_active,
           p->mon.sdr_white_nits, p->mon.max_nits, p->mon.headroom, p->generation);
  dt_presenter_window_report_headroom(p->window, &report);
}

static void _refresh_monitor(_win32_platform_t *p)
{
  const _monitor_state_t prev = p->mon;
  p->mon = _query_monitor(p->hwnd);

  const gboolean monitor_changed = (p->mon.monitor != prev.monitor);
  const gboolean mode_changed = (p->mon.advanced_color != prev.advanced_color)
                                || (p->mon.hdr_active != prev.hdr_active);
  const gboolean sdr_changed = fabsf(p->mon.sdr_white_nits - prev.sdr_white_nits) > 0.5f;
  const gboolean headroom_changed = fabsf(p->mon.headroom - prev.headroom) > 1e-3f;

  if(monitor_changed || mode_changed)
    p->generation++;

  if(monitor_changed || mode_changed || headroom_changed)
    _report_headroom(p);

  if(mode_changed)
    dt_presenter_window_choose(p->window);

  if(sdr_changed && p->mon.advanced_color)
  {
    // encoding matrix scales by sdr_white_nits / 80.0: redraw so the layered
    // backend re-encodes the image layer for the new desktop white level
    dt_presenter_window_redraw(p->window);
  }
}

static gboolean _on_configure_event(GtkWidget *widget,
                                    GdkEventConfigure *event,
                                    gpointer data)
{
  (void)widget;
  (void)event;
  _win32_platform_t *p = static_cast<_win32_platform_t *>(data);
  if(MonitorFromWindow(p->hwnd, MONITOR_DEFAULTTONEAREST) != p->mon.monitor)
    _refresh_monitor(p);
  return FALSE;
}

static GdkFilterReturn _win32_event_filter(GdkXEvent *xevent,
                                           GdkEvent *event,
                                           gpointer data)
{
  (void)event;
  _win32_platform_t *p = static_cast<_win32_platform_t *>(data);
  const MSG *msg = static_cast<const MSG *>(xevent);
  if(!msg || msg->hwnd != p->hwnd) return GDK_FILTER_CONTINUE;

  switch(msg->message)
  {
    case WM_DISPLAYCHANGE:
    case WM_SETTINGCHANGE:
    case WM_DPICHANGED:
      _refresh_monitor(p);
      break;
    case WM_ACTIVATE:
      if(LOWORD(msg->wParam) != WA_INACTIVE)
        _refresh_monitor(p);
      break;
    case WM_MOVE:
    case WM_WINDOWPOSCHANGED:
      if(MonitorFromWindow(p->hwnd, MONITOR_DEFAULTTONEAREST) != p->mon.monitor)
        _refresh_monitor(p);
      break;
    default:
      break;
  }
  return GDK_FILTER_CONTINUE;
}

/* DirectComposition + D3D11 layers */

static gboolean _layer_init(_win32_transport_t *t,
                            _layer_t *layer,
                            const gboolean is_image)
{
  memset(layer, 0, sizeof(_layer_t));
  layer->is_image = is_image;
  if(FAILED(t->dcomp->CreateVisual(&layer->visual))) return FALSE;
  if(FAILED(t->dcomp->CreateScaleTransform(&layer->scale_transform))) return FALSE;
  return TRUE;
}

static void _layer_unmap(_win32_transport_t *t,
                         _layer_t *layer)
{
  if(layer->mapped && layer->staging[layer->reserved])
  {
    t->context->Unmap(layer->staging[layer->reserved], 0);
    layer->mapped = FALSE;
  }
}

static void _layer_release_staging(_win32_transport_t *t,
                                   _layer_t *layer)
{
  _layer_unmap(t, layer);
  for(int k = 0; k < 2; k++)
    _safe_release(layer->staging[k]);
}

static void _layer_free(_win32_transport_t *t,
                        _layer_t *layer)
{
  _layer_release_staging(t, layer);
  if(layer->visual) layer->visual->SetContent(nullptr);
  _safe_release(layer->swapchain);
  _safe_release(layer->scale_transform);
  _safe_release(layer->visual);
  memset(layer, 0, sizeof(_layer_t));
}

static void *_layer_reserve(_win32_transport_t *t,
                            _layer_t *layer,
                            const int width,
                            const int height)
{
  if(t->device_lost || width <= 0 || height <= 0) return nullptr;

  _layer_unmap(t, layer);

  const DXGI_FORMAT fmt = layer->is_image ? DXGI_FORMAT_R16G16B16A16_FLOAT : DXGI_FORMAT_B8G8R8A8_UNORM;

  if(!layer->swapchain)
  {
    DXGI_SWAP_CHAIN_DESC1 desc = {};
    desc.Width = static_cast<UINT>(width);
    desc.Height = static_cast<UINT>(height);
    desc.Format = fmt;
    desc.Stereo = FALSE;
    desc.SampleDesc.Count = 1;
    desc.SampleDesc.Quality = 0;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.Scaling = DXGI_SCALING_STRETCH;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
    desc.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;

    HRESULT hr = t->factory->CreateSwapChainForComposition(t->device, &desc, nullptr, &layer->swapchain);
    if(FAILED(hr))
    {
      dt_print(DT_DEBUG_CONTROL, "[presenter win32] CreateSwapChainForComposition failed: 0x%08lx",
               static_cast<unsigned long>(hr));
      if(hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) t->device_lost = TRUE;
      return nullptr;
    }

    if(layer->is_image)
    {
      IDXGISwapChain3 *sc3 = nullptr;
      if(SUCCEEDED(layer->swapchain->QueryInterface(__uuidof(IDXGISwapChain3), reinterpret_cast<void **>(&sc3)))
         && sc3)
      {
        HRESULT cs_hr = sc3->SetColorSpace1(DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709);
        sc3->Release();
        if(FAILED(cs_hr))
        {
          dt_print(DT_DEBUG_CONTROL, "[presenter win32] SetColorSpace1(scRGB) failed: 0x%08lx",
                   static_cast<unsigned long>(cs_hr));
          _safe_release(layer->swapchain);
          return nullptr;
        }
      }
      else
      {
        _safe_release(layer->swapchain);
        return nullptr;
      }
    }

    if(FAILED(layer->visual->SetContent(layer->swapchain)))
    {
      _safe_release(layer->swapchain);
      return nullptr;
    }

    layer->width = width;
    layer->height = height;
  }
  else if(layer->width != width || layer->height != height)
  {
    _layer_release_staging(t, layer);
    HRESULT hr = layer->swapchain->ResizeBuffers(2, static_cast<UINT>(width),
                                                 static_cast<UINT>(height), fmt, 0);
    if(FAILED(hr))
    {
      dt_print(DT_DEBUG_CONTROL, "[presenter win32] ResizeBuffers failed: 0x%08lx",
               static_cast<unsigned long>(hr));
      if(hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) t->device_lost = TRUE;
      return nullptr;
    }
    layer->width = width;
    layer->height = height;
  }

  const int slot = layer->next_slot;
  if(!layer->staging[slot])
  {
    D3D11_TEXTURE2D_DESC td = {};
    td.Width = static_cast<UINT>(width);
    td.Height = static_cast<UINT>(height);
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = fmt;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_STAGING;
    td.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;

    HRESULT hr = t->device->CreateTexture2D(&td, nullptr, &layer->staging[slot]);
    if(FAILED(hr))
    {
      if(hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) t->device_lost = TRUE;
      return nullptr;
    }
  }

  D3D11_MAPPED_SUBRESOURCE mapped = {};
  HRESULT hr = t->context->Map(layer->staging[slot], 0, D3D11_MAP_WRITE, 0, &mapped);
  if(FAILED(hr))
  {
    if(hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET) t->device_lost = TRUE;
    return nullptr;
  }

  layer->reserved = slot;
  layer->mapped = TRUE;
  layer->stride = mapped.RowPitch;
  return mapped.pData;
}

static void _layer_commit(_win32_transport_t *t,
                          _layer_t *layer)
{
  if(!layer->mapped || !layer->swapchain) return;

  const int slot = layer->reserved;
  t->context->Unmap(layer->staging[slot], 0);
  layer->mapped = FALSE;

  ID3D11Texture2D *backbuf = nullptr;
  if(SUCCEEDED(layer->swapchain->GetBuffer(0, __uuidof(ID3D11Texture2D),
                                           reinterpret_cast<void **>(&backbuf)))
     && backbuf)
  {
    t->context->CopyResource(backbuf, layer->staging[slot]);
    backbuf->Release();
  }

  HRESULT hr = layer->swapchain->Present(0, 0);
  if(hr == DXGI_ERROR_DEVICE_REMOVED || hr == DXGI_ERROR_DEVICE_RESET)
    t->device_lost = TRUE;

  layer->next_slot = slot ^ 1;
}

static void _place_layer(_win32_transport_t *t,
                         _layer_t *layer,
                         const dt_presenter_layers_t *layers)
{
  RECT rc = {};
  GetClientRect(t->p->hwnd, &rc);
  const int alloc_w = gtk_widget_get_allocated_width(t->p->toplevel);
  const int alloc_h = gtk_widget_get_allocated_height(t->p->toplevel);

  float px_per_log_x = static_cast<float>(layers->scale);
  float px_per_log_y = static_cast<float>(layers->scale);
  if(alloc_w > 0 && alloc_h > 0 && rc.right > 0 && rc.bottom > 0)
  {
    px_per_log_x = static_cast<float>(rc.right) / static_cast<float>(alloc_w);
    px_per_log_y = static_cast<float>(rc.bottom) / static_cast<float>(alloc_h);
  }

  layer->visual->SetOffsetX(static_cast<float>(layers->x) * px_per_log_x);
  layer->visual->SetOffsetY(static_cast<float>(layers->y) * px_per_log_y);

  const float sx = px_per_log_x / static_cast<float>(layers->scale);
  const float sy = px_per_log_y / static_cast<float>(layers->scale);
  if(fabsf(sx - 1.0f) > 1e-3f || fabsf(sy - 1.0f) > 1e-3f)
  {
    layer->scale_transform->SetCenterX(0.0f);
    layer->scale_transform->SetCenterY(0.0f);
    layer->scale_transform->SetScaleX(sx);
    layer->scale_transform->SetScaleY(sy);
    layer->visual->SetTransform(layer->scale_transform);
  }
  else
  {
    layer->visual->SetTransform(static_cast<IDCompositionTransform *>(nullptr));
  }
}

static void _widget_attach(_win32_transport_t *t,
                           _widget_t *w)
{
  if(w->attached) return;
  t->root->AddVisual(w->image.visual, FALSE, nullptr);
  t->root->AddVisual(w->foreground.visual, TRUE, w->image.visual);
  w->attached = TRUE;
}

static void _widget_detach(_win32_transport_t *t,
                           _widget_t *w)
{
  if(!w->attached) return;
  t->root->RemoveVisual(w->foreground.visual);
  t->root->RemoveVisual(w->image.visual);
  w->attached = FALSE;
}

/* transport interface */

static gboolean _reserve(dt_presenter_transport_t *self,
                         GtkWidget *widget,
                         void **widget_data,
                         const dt_presenter_layers_t *layers,
                         dt_presenter_reservation_t *reservation)
{
  (void)widget;
  _win32_transport_t *t = reinterpret_cast<_win32_transport_t *>(self);
  if(t->device_lost) return FALSE;

  _widget_t *w = static_cast<_widget_t *>(*widget_data);
  if(!w)
  {
    w = g_new0(_widget_t, 1);
    if(!_layer_init(t, &w->image, TRUE) || !_layer_init(t, &w->foreground, FALSE))
    {
      _layer_free(t, &w->foreground);
      _layer_free(t, &w->image);
      g_free(w);
      return FALSE;
    }
    t->widgets = g_list_prepend(t->widgets, w);
    *widget_data = w;
  }

  uint8_t *foreground = static_cast<uint8_t *>(
    _layer_reserve(t, &w->foreground, layers->width, layers->height));
  if(!foreground) return FALSE;

  uint16_t *image = static_cast<uint16_t *>(
    _layer_reserve(t, &w->image, layers->width, layers->height));
  w->layers = *layers;

  // scRGB defines 1.0 == 80 nits linear Rec.709; scale linear BT.2020 so
  // reference white (1.0) matches Windows' current SDR white level exactly.
  const float sdr_scale = t->p->mon.sdr_white_nits / 80.0f;

  reservation->foreground = foreground;
  reservation->foreground_stride = w->foreground.stride;
  reservation->image = image;
  reservation->image_stride = w->image.stride;
  reservation->encoding.storage = DT_PRESENTER_FLOAT16;
  reservation->encoding.clip[0] = 0.0f;
  reservation->encoding.clip[1] = t->headroom;
  for(int r = 0; r < 3; r++)
    for(int c = 0; c < 3; c++)
      reservation->encoding.matrix[r][c] = kRec2020ToRec709[r][c] * sdr_scale;

  return TRUE;
}

static void _commit(dt_presenter_transport_t *self,
                    void **widget_data,
                    const gboolean image)
{
  _win32_transport_t *t = reinterpret_cast<_win32_transport_t *>(self);
  _widget_t *w = static_cast<_widget_t *>(*widget_data);
  if(!w) return;

  _widget_attach(t, w);
  _place_layer(t, &w->image, &w->layers);
  _place_layer(t, &w->foreground, &w->layers);

  if(image)
    _layer_commit(t, &w->image);
  else
    _layer_unmap(t, &w->image);

  _layer_commit(t, &w->foreground);
  t->dcomp->Commit();
}

static void _clear(dt_presenter_transport_t *self,
                   void **widget_data)
{
  _win32_transport_t *t = reinterpret_cast<_win32_transport_t *>(self);
  _widget_t *w = static_cast<_widget_t *>(*widget_data);
  if(!w) return;

  _layer_unmap(t, &w->image);
  _layer_unmap(t, &w->foreground);
  _widget_detach(t, w);
  t->dcomp->Commit();
}

static void _release(dt_presenter_transport_t *self,
                     void **widget_data)
{
  _win32_transport_t *t = reinterpret_cast<_win32_transport_t *>(self);
  _widget_t *w = static_cast<_widget_t *>(*widget_data);
  if(!w) return;

  _widget_detach(t, w);
  _layer_free(t, &w->foreground);
  _layer_free(t, &w->image);
  t->dcomp->Commit();
  t->widgets = g_list_remove(t->widgets, w);
  g_free(w);
  *widget_data = nullptr;
}

static void _free(dt_presenter_transport_t *self)
{
  _win32_transport_t *t = reinterpret_cast<_win32_transport_t *>(self);
  if(t->paint_handler)
    g_signal_handler_disconnect(t->clock, t->paint_handler);

  for(GList *l = t->widgets; l; l = g_list_next(l))
  {
    _widget_t *w = static_cast<_widget_t *>(l->data);
    _widget_detach(t, w);
    _layer_free(t, &w->foreground);
    _layer_free(t, &w->image);
    g_free(w);
  }
  g_list_free(t->widgets);

  if(t->target) t->target->SetRoot(nullptr);
  if(t->dcomp) t->dcomp->Commit();

  _safe_release(t->root);
  _safe_release(t->target);
  _safe_release(t->dcomp);
  _safe_release(t->factory);
  _safe_release(t->context);
  _safe_release(t->device);

  if(t->p && t->p->transport == t) t->p->transport = nullptr;
  g_free(t);
}

static void _set_output(_win32_transport_t *t)
{
  dt_display_output_t output = {};
  output.image.type = DT_COLORSPACE_LIN_REC2020;
  output.image.intent = DT_INTENT_RELATIVE_COLORIMETRIC;
  output.image.headroom = t->headroom;
  output.device.type = DT_COLORSPACE_SRGB;
  output.device.intent = DT_INTENT_RELATIVE_COLORIMETRIC;
  output.device.headroom = 1.0f;
  output.format = DT_FRAME_FLOAT;
  dt_presenter_window_set_output(t->p->window, &output);
}

static void _target(dt_presenter_transport_t *self,
                    const float headroom)
{
  _win32_transport_t *t = reinterpret_cast<_win32_transport_t *>(self);
  t->headroom = headroom;
  _set_output(t);
}

// GDK3's Win32 backend draws all widgets and blits its GDI DIB inside the
// frame clock's "paint" signal, so presenting right after "paint" keeps the
// DirectComposition layers synchronized with GTK's surface.
static void _paint(GdkFrameClock *clock,
                   _win32_transport_t *t)
{
  (void)clock;
  if(t->p && MonitorFromWindow(t->p->hwnd, MONITOR_DEFAULTTONEAREST) != t->p->mon.monitor)
    _refresh_monitor(t->p);
  if(t->transport.layered) dt_presenter_layered_present(t->transport.layered);
}

static dt_presenter_transport_t *_transport_new(dt_presenter_platform_t *self,
                                                gchar **reason)
{
  _win32_platform_t *p = reinterpret_cast<_win32_platform_t *>(self);
  *reason = nullptr;

  const D3D_FEATURE_LEVEL levels[] = {
    D3D_FEATURE_LEVEL_11_1,
    D3D_FEATURE_LEVEL_11_0,
  };
  ID3D11Device *device = nullptr;
  ID3D11DeviceContext *context = nullptr;
  HRESULT hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                 D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                                 levels, G_N_ELEMENTS(levels), D3D11_SDK_VERSION,
                                 &device, nullptr, &context);
  if(FAILED(hr))
  {
    hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_WARP, nullptr,
                           D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                           levels, G_N_ELEMENTS(levels), D3D11_SDK_VERSION,
                           &device, nullptr, &context);
  }
  if(FAILED(hr) || !device || !context)
  {
    _safe_release(context);
    _safe_release(device);
    *reason = g_strdup_printf("D3D11CreateDevice failed (0x%08lx)", static_cast<unsigned long>(hr));
    return nullptr;
  }

  IDXGIDevice *dxgi_device = nullptr;
  IDXGIAdapter *adapter = nullptr;
  IDXGIFactory2 *factory = nullptr;
  IDCompositionDevice *dcomp = nullptr;
  IDCompositionTarget *target = nullptr;
  IDCompositionVisual *root = nullptr;

  hr = device->QueryInterface(__uuidof(IDXGIDevice), reinterpret_cast<void **>(&dxgi_device));
  if(SUCCEEDED(hr)) hr = dxgi_device->GetAdapter(&adapter);
  if(SUCCEEDED(hr)) hr = adapter->GetParent(__uuidof(IDXGIFactory2), reinterpret_cast<void **>(&factory));
  if(SUCCEEDED(hr)) hr = DCompositionCreateDevice(dxgi_device, __uuidof(IDCompositionDevice),
                                                  reinterpret_cast<void **>(&dcomp));
  if(SUCCEEDED(hr)) hr = dcomp->CreateTargetForHwnd(p->hwnd, TRUE, &target);
  if(SUCCEEDED(hr)) hr = dcomp->CreateVisual(&root);
  if(SUCCEEDED(hr)) hr = target->SetRoot(root);
  if(SUCCEEDED(hr)) hr = dcomp->Commit();

  _safe_release(adapter);
  _safe_release(dxgi_device);

  if(FAILED(hr))
  {
    _safe_release(root);
    _safe_release(target);
    _safe_release(dcomp);
    _safe_release(factory);
    _safe_release(context);
    _safe_release(device);
    *reason = g_strdup_printf("DirectComposition setup failed (0x%08lx)", static_cast<unsigned long>(hr));
    return nullptr;
  }

  _win32_transport_t *t = g_new0(_win32_transport_t, 1);
  t->p = p;
  t->device = device;
  t->context = context;
  t->factory = factory;
  t->dcomp = dcomp;
  t->target = target;
  t->root = root;
  t->headroom = dt_presenter_window_target(p->window);
  t->transport.reserve = _reserve;
  t->transport.commit = _commit;
  t->transport.clear = _clear;
  t->transport.release = _release;
  t->transport.free = _free;
  t->transport.target = _target;
  // GTK3 on Win32 draws popovers into the toplevel GDI surface below our
  // DirectComposition layers: presenter_layers.c replays them on foreground
  t->transport.popovers_above = FALSE;

  t->clock = gdk_window_get_frame_clock(p->gdk_window);
  t->paint_handler = g_signal_connect_after(t->clock, "paint", G_CALLBACK(_paint), t);

  p->transport = t;
  _set_output(t);
  dt_print(DT_DEBUG_CONTROL,
           "[presenter win32] DirectComposition scRGB HDR transport active (sdr=%.1f nits, max=%.1f nits, headroom=%.2f)",
           p->mon.sdr_white_nits, p->mon.max_nits, t->headroom);
  return &t->transport;
}

/* platform interface */

static gboolean _native(dt_presenter_platform_t *self)
{
  _win32_platform_t *p = reinterpret_cast<_win32_platform_t *>(self);
  return p->mon.advanced_color;
}

static void _platform_free(dt_presenter_platform_t *self)
{
  _win32_platform_t *p = reinterpret_cast<_win32_platform_t *>(self);
  if(p->configure_handler && p->toplevel)
    g_signal_handler_disconnect(p->toplevel, p->configure_handler);
  if(p->gdk_window)
    gdk_window_remove_filter(p->gdk_window, _win32_event_filter, p);
  g_free(p);
}

extern "C" dt_presenter_platform_t *dt_presenter_win32_new(GtkWidget *toplevel,
                                                           dt_presenter_window_t *window,
                                                           gchar **reason)
{
  *reason = nullptr;
  GdkWindow *gdk_window = gtk_widget_get_window(toplevel);
  if(!gdk_window || !GDK_IS_WIN32_WINDOW(gdk_window)) return nullptr;

  // Always query HWND on the toplevel window only, never child widgets (#20442)
  HWND hwnd = reinterpret_cast<HWND>(gdk_win32_window_get_handle(gdk_window));
  if(!hwnd)
  {
    *reason = g_strdup("the toplevel window has no Win32 HWND");
    return nullptr;
  }

  _win32_platform_t *p = g_new0(_win32_platform_t, 1);
  p->window = window;
  p->toplevel = toplevel;
  p->gdk_window = gdk_window;
  p->hwnd = hwnd;
  p->mon = _query_monitor(hwnd);

  gdk_window_add_filter(gdk_window, _win32_event_filter, p);
  p->configure_handler = g_signal_connect(toplevel, "configure-event",
                                          G_CALLBACK(_on_configure_event), p);

  p->platform.native = _native;
  p->platform.transport = _transport_new;
  p->platform.free = _platform_free;

  _report_headroom(p);
  return &p->platform;
}
