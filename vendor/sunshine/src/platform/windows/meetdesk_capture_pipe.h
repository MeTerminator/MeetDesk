#pragma once

#include <array>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <d3d11.h>
#include <dxgi.h>
#include <string>
#include <vector>
#include <windows.h>

namespace platf::dxgi {
  // One client for the lifetime of this duplication backend. The host accepts
  // only its own Sunshine PID and the display selected by the authorized peer.
  class meetdesk_capture_pipe {
  public:
    meetdesk_capture_pipe() = default;
    meetdesk_capture_pipe(const meetdesk_capture_pipe &) = delete;

    ~meetdesk_capture_pipe() {
      if (active()) {
        CloseHandle(pipe);
      }
    }

    bool active() const {
      return pipe != INVALID_HANDLE_VALUE;
    }

    static bool available(HRESULT status) {
      return (status == E_ACCESSDENIED || status == DXGI_ERROR_ACCESS_DENIED) && std::getenv("MEETDESK_CAPTURE_PIPE");
    }

    bool open(const std::string &display) {
      const char *path = std::getenv("MEETDESK_CAPTURE_PIPE");
      if (!path || display.empty() || display.size() > 255) {
        return false;
      }
      pipe = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr);
      if (!active()) {
        return false;
      }
      ULONG server_pid = 0;
      const char *expected = std::getenv("MEETDESK_CAPTURE_HOST_PID");
      if (!expected || !GetNamedPipeServerProcessId(pipe, &server_pid) || std::to_string(server_pid) != expected) {
        return false;
      }
      std::string request(1, static_cast<char>(display.size()));
      request += display;
      DWORD sent = 0;
      return WriteFile(pipe, request.data(), static_cast<DWORD>(request.size()), &sent, nullptr) && sent == request.size();
    }

    // S_FALSE means the helper has no new desktop image.
    HRESULT next(ID3D11Device *device, UINT width, UINT height, IDXGIResource **resource) {
      std::array<std::uint32_t, 2> size {};
      if (!read_exact(size.data(), sizeof(size))) {
        return E_FAIL;
      }
      if (!size[0] && !size[1]) {
        return S_FALSE;
      }
      if (size[0] != width || size[1] != height || !width || !height || static_cast<uint64_t>(width) * height > 8192ULL * 4320) {
        return E_FAIL;
      }
      pixels.resize(static_cast<size_t>(width) * height * 4);
      if (!read_exact(pixels.data(), static_cast<DWORD>(pixels.size()))) {
        return E_FAIL;
      }

      D3D11_TEXTURE2D_DESC desc {};
      desc.Width = width;
      desc.Height = height;
      desc.ArraySize = desc.MipLevels = desc.SampleDesc.Count = 1;
      desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      desc.Usage = D3D11_USAGE_IMMUTABLE;
      desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
      D3D11_SUBRESOURCE_DATA data {pixels.data(), width * 4, 0};
      ID3D11Texture2D *texture = nullptr;
      HRESULT hr = device->CreateTexture2D(&desc, &data, &texture);
      if (FAILED(hr)) {
        return hr;
      }
      hr = texture->QueryInterface(IID_IDXGIResource, reinterpret_cast<void **>(resource));
      texture->Release();
      return hr;
    }

  private:
    HANDLE pipe = INVALID_HANDLE_VALUE;
    std::vector<std::uint8_t> pixels;

    bool read_exact(void *dest, DWORD length) {
      auto *out = static_cast<std::uint8_t *>(dest);
      while (length) {
        DWORD count = 0;
        if (!ReadFile(pipe, out, length, &count, nullptr) || !count) {
          return false;
        }
        out += count;
        length -= count;
      }
      return true;
    }
  };
}  // namespace platf::dxgi
