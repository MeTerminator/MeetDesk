#include <windows.h>
#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <mmdeviceapi.h>
#include <wrl.h>
#include <array>

using namespace Microsoft::WRL;

namespace {
struct Event {
    HANDLE handle = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    ~Event() { if (handle) CloseHandle(handle); }
};

class Activation final : public RuntimeClass<RuntimeClassFlags<ClassicCom>,
                                             IActivateAudioInterfaceCompletionHandler, FtmBase> {
public:
    Event done;
    HRESULT STDMETHODCALLTYPE ActivateCompleted(IActivateAudioInterfaceAsyncOperation*) override {
        SetEvent(done.handle);
        return S_OK;
    }
};

using Ready = void (*)(void*);
using Packet = void (*)(void*, const float*);
using Stopping = bool (*)(void*);

HRESULT capture(void* context, Ready ready, Packet packet, Stopping stopping) {
    auto completion = Make<Activation>();
    if (!completion || !completion->done.handle) return E_OUTOFMEMORY;
    // Capture the desktop mix before endpoint gain. Excluding our process tree also
    // prevents incoming voice played by the host from being echoed to the viewer.
    AUDIOCLIENT_ACTIVATION_PARAMS params{};
    params.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
    params.ProcessLoopbackParams.TargetProcessId = GetCurrentProcessId();
    params.ProcessLoopbackParams.ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE;
    PROPVARIANT variant{};
    variant.vt = VT_BLOB;
    variant.blob = {sizeof(params), reinterpret_cast<BYTE*>(&params)};
    ComPtr<IActivateAudioInterfaceAsyncOperation> operation;
    HRESULT hr = ActivateAudioInterfaceAsync(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
        __uuidof(IAudioClient), &variant, completion.Get(), &operation);
    if (FAILED(hr)) return hr;
    if (WaitForSingleObject(completion->done.handle, 3000) != WAIT_OBJECT_0)
        return HRESULT_FROM_WIN32(ERROR_TIMEOUT);
    HRESULT activation;
    ComPtr<IUnknown> object;
    hr = operation->GetActivateResult(&activation, &object);
    if (FAILED(hr)) return hr;
    if (FAILED(activation)) return activation;
    ComPtr<IAudioClient> client;
    hr = object.As(&client);
    if (FAILED(hr)) return hr;
    WAVEFORMATEX format{WAVE_FORMAT_PCM, 2, 48000, 192000, 4, 16, 0};
    hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK |
        AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
        0, 0, &format, nullptr);
    if (FAILED(hr)) return hr;
    Event samples;
    if (!samples.handle) return HRESULT_FROM_WIN32(GetLastError());
    hr = client->SetEventHandle(samples.handle);
    if (FAILED(hr)) return hr;
    ComPtr<IAudioCaptureClient> reader;
    hr = client->GetService(IID_PPV_ARGS(&reader));
    if (FAILED(hr)) return hr;
    hr = client->Start();
    if (FAILED(hr)) return hr;
    ready(context);
    std::array<float, 960> frame;
    size_t used = 0;
    while (!stopping(context)) {
        DWORD wait = WaitForSingleObject(samples.handle, 50);
        if (wait == WAIT_TIMEOUT) continue;
        if (wait != WAIT_OBJECT_0) return HRESULT_FROM_WIN32(GetLastError());
        for (;;) {
            BYTE* bytes = nullptr;
            UINT32 frames;
            DWORD flags;
            hr = reader->GetBuffer(&bytes, &frames, &flags, nullptr, nullptr);
            if (hr == AUDCLNT_S_BUFFER_EMPTY) break;
            if (FAILED(hr)) return hr;
            auto pcm = reinterpret_cast<const short*>(bytes);
            for (size_t i = 0; i < size_t(frames) * 2; ++i) {
                frame[used++] = (flags & AUDCLNT_BUFFERFLAGS_SILENT) ? 0.f : pcm[i] / 32768.f;
                if (used == frame.size()) {
                    packet(context, frame.data());
                    used = 0;
                }
            }
            hr = reader->ReleaseBuffer(frames);
            if (FAILED(hr)) return hr;
        }
    }
    return client->Stop();
}
}

extern "C" HRESULT meetdesk_capture_desktop_audio(void* context, Ready ready, Packet packet, Stopping stop) {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr)) return hr;
    hr = capture(context, ready, packet, stop);
    CoUninitialize();
    return hr;
}
