/**
 * @file src/packet_pacing.h
 * @brief Timing and batch limits for paced video UDP writes.
 */
#pragma once

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>

namespace video {
  /** @brief Timing for one frame, including parity packets. */
  struct packet_pacing_t {
    std::chrono::nanoseconds packet_interval;  ///< Time budget per wire packet.
    std::size_t batch;  ///< Maximum datagrams per socket write.
  };

  /**
   * @brief Schedule batches against a bitrate budget and the frame deadline.
   * @param packet_bytes Nonzero negotiated datagram size.
   * @param frame_bytes Encoded frame size before parity.
   * @param fec_percent Parity overhead relative to the data packets.
   * @param kbps Current stream budget.
   * @param fps Current stream frame rate.
   * @return Packet interval and up to one millisecond of packets per batch.
   */
  constexpr packet_pacing_t packet_pacing(std::size_t packet_bytes, std::size_t frame_bytes, int fec_percent, int kbps, int fps) {
    const auto data = std::max<std::int64_t>(1, (frame_bytes + packet_bytes - 1) / packet_bytes);
    const auto shards = data + (data * std::clamp(fec_percent, 0, 100) + 99) / 100;
    const auto budget_ns = static_cast<std::int64_t>(packet_bytes) * 8000000 / (2 * std::clamp(kbps, 1000, 500000));
    const auto deadline_ns = 1000000000LL / std::clamp(fps, 5, 240) / shards;
    const auto ns = std::max<std::int64_t>(1, std::min<std::int64_t>(budget_ns, deadline_ns));
    const auto max_batch = std::clamp<std::size_t>(65536 / packet_bytes, 1, 64);
    return {std::chrono::nanoseconds(ns), std::clamp<std::size_t>(1000000 / ns, 1, max_batch)};
  }
}  // namespace video
