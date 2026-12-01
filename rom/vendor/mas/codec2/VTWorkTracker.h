/*
 * Mac Android Subsystem - Thread-safe pending C2Work tracker for matching
 * asynchronous VideoToolbox decoded outputs (which may arrive out of decode
 * order due to B-frames) back to SimpleC2Component frameIndex values.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_VT_WORK_TRACKER_H
#define MAS_VT_WORK_TRACKER_H

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <optional>
#include <vector>

namespace mas::codec2 {

struct PendingWorkEntry {
    uint64_t frame_index = 0;
    int64_t pts_us = 0;
    bool is_eos = false;
};

class VTWorkTracker {
public:
    /// Registers an input C2Work item awaiting asynchronous output.
    void enqueue(uint64_t frame_index, int64_t pts_us, bool is_eos = false) {
        std::lock_guard<std::mutex> lock(mutex_);
        pending_.push_back(PendingWorkEntry{frame_index, pts_us, is_eos});
    }

    /// Matches a decoded output frame's `pts_us` to the earliest pending work
    /// item with that exact PTS; falls back to FIFO head if timestamps were
    /// rewritten or duplicated by the bitstream.
    std::optional<PendingWorkEntry> takeForPts(int64_t pts_us) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (pending_.empty()) return std::nullopt;

        for (auto it = pending_.begin(); it != pending_.end(); ++it) {
            if (it->pts_us == pts_us) {
                PendingWorkEntry matched = *it;
                pending_.erase(it);
                if (pending_.empty()) cv_.notify_all();
                return matched;
            }
        }

        PendingWorkEntry front = pending_.front();
        pending_.pop_front();
        if (pending_.empty()) cv_.notify_all();
        return front;
    }

    /// Blocks until all pending work entries have been matched/cleared or timeout expires.
    bool waitUntilEmpty(std::chrono::milliseconds timeout) const {
        std::unique_lock<std::mutex> lock(mutex_);
        return cv_.wait_for(lock, timeout, [this]() { return pending_.empty(); });
    }

    /// Removes and returns all currently pending entries (used on flush/reset/EOS).
    std::vector<PendingWorkEntry> clearAll() {
        std::lock_guard<std::mutex> lock(mutex_);
        std::vector<PendingWorkEntry> drained(pending_.begin(), pending_.end());
        pending_.clear();
        cv_.notify_all();
        return drained;
    }

    size_t pendingCount() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return pending_.size();
    }

private:
    mutable std::mutex mutex_;
    mutable std::condition_variable cv_;
    std::deque<PendingWorkEntry> pending_;
};

}  // namespace mas::codec2

#endif  // MAS_VT_WORK_TRACKER_H
