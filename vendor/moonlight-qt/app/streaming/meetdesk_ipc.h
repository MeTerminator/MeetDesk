#pragma once

#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace MeetDeskIpc {
    inline bool enabled()
    {
        static const char* value = std::getenv("MEETDESK_MOONLIGHT_PIPE");
        return value != nullptr && std::strcmp(value, "1") == 0;
    }

    inline void notify(const char* event)
    {
        if (enabled()) {
            std::puts(event);
            std::fflush(stdout);
        }
    }
}
