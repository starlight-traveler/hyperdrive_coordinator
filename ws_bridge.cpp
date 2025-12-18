#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include <atomic>
#include <array>
#include <algorithm>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cerrno>
#include <cstring>
#include <iostream>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

void logLine(const std::string& msg) {
    std::cout << "[UDP] " << msg << "\n";
}

enum class Role : uint8_t { Device = 0, Operator = 1 };

constexpr uint8_t kTelemetryType = 0x01;
constexpr uint8_t kCommandType = 0x10;
constexpr uint8_t kSlowDownCmd = 0x05;
constexpr size_t kTelemetryMinLen = 13;  // see ios_app/WireProtocol.swift
constexpr size_t kCommandMinLen = 3;

struct Packet {
    std::string room;
    Role role = Role::Device;
    std::vector<uint8_t> payload;
};

// Packet layout:
// [1 byte roomLen][1 byte role (0=device,1=operator)][room bytes][payload...]
std::optional<Packet> parsePacket(const uint8_t* data, size_t len) {
    if (len < 3) {
        return std::nullopt;
    }
    uint8_t roomLen = data[0];
    if (roomLen == 0 || len < static_cast<size_t>(2 + roomLen)) {
        return std::nullopt;
    }
    uint8_t roleByte = data[1];
    Role role;
    if (roleByte == 0) {
        role = Role::Device;
    } else if (roleByte == 1) {
        role = Role::Operator;
    } else {
        return std::nullopt;
    }

    Packet pkt;
    pkt.room.assign(reinterpret_cast<const char*>(data + 2), roomLen);
    pkt.role = role;
    pkt.payload.insert(pkt.payload.end(), data + 2 + roomLen, data + len);
    return pkt;
}

struct Endpoint {
    sockaddr_in addr{};
    std::chrono::system_clock::time_point lastSeen{};
};

struct Device {
    Endpoint ep;
    std::string id;  // optional stable identifier from client
};

bool sameEndpoint(const Endpoint& a, const Endpoint& b) {
    return a.addr.sin_addr.s_addr == b.addr.sin_addr.s_addr &&
           a.addr.sin_port == b.addr.sin_port;
}

std::string describePeer(const sockaddr_in& addr) {
    char buffer[INET_ADDRSTRLEN];
    inet_ntop(AF_INET, &(addr.sin_addr), buffer, sizeof(buffer));
    std::string s(buffer);
    s += ":" + std::to_string(ntohs(addr.sin_port));
    return s;
}

std::string hexByte(uint8_t b) {
    const char* digits = "0123456789ABCDEF";
    std::string s = "0x";
    s.push_back(digits[(b >> 4) & 0x0F]);
    s.push_back(digits[b & 0x0F]);
    return s;
}

// Telemetry payload may include a trailing [len][id bytes].
std::optional<std::string> extractDeviceIdFromTelemetry(const std::vector<uint8_t>& payload) {
    if (payload.size() <= kTelemetryMinLen) {
        return std::nullopt;  // too short for an id
    }
    // Base telemetry is 13 bytes; byte 13 is length
    const size_t lenIdx = 13;
    uint8_t idLen = payload[lenIdx];
    if (idLen == 0) {
        return std::nullopt;
    }
    if (payload.size() < lenIdx + 1 + idLen) {
        return std::nullopt;  // malformed length
    }
    return std::string(reinterpret_cast<const char*>(payload.data() + lenIdx + 1), idLen);
}

// Slow-down command can optionally include [len][id bytes] after the first 3 bytes.
std::optional<std::string> extractDeviceIdFromCommand(const std::vector<uint8_t>& payload) {
    if (payload.size() <= kCommandMinLen) {
        return std::nullopt;
    }
    const size_t lenIdx = 3;
    uint8_t idLen = payload[lenIdx];
    if (idLen == 0) {
        return std::nullopt;
    }
    if (payload.size() < lenIdx + 1 + idLen) {
        return std::nullopt;
    }
    return std::string(reinterpret_cast<const char*>(payload.data() + lenIdx + 1), idLen);
}

class RoomTable {
public:
    void upsert(const std::string& room,
                Role role,
                const Endpoint& ep,
                int sock,
                const std::vector<uint8_t>& payload) {
        bool isSlowDown = payload.size() >= 2 && payload[0] == kCommandType && payload[1] == kSlowDownCmd;
        std::optional<std::string> deviceId;
        if (!payload.empty() && payload[0] == kTelemetryType) {
            deviceId = extractDeviceIdFromTelemetry(payload);
        } else if (isSlowDown) {
            deviceId = extractDeviceIdFromCommand(payload);
        }
        auto [roomIt, inserted] = rooms_.try_emplace(room);
        auto& entry = roomIt->second;
        if (inserted) {
            logLine("created room '" + room + "'");
        }
        auto now = std::chrono::system_clock::now();

        if (role == Role::Device) {
            Device* found = nullptr;
            if (deviceId) {
                for (auto& dev : entry.devices) {
                    if (!dev.id.empty() && dev.id == *deviceId) {
                        // Same device, update endpoint if it changed
                        if (!sameEndpoint(dev.ep, ep)) {
                            dev.ep.addr.sin_addr = ep.addr.sin_addr;
                            dev.ep.addr.sin_port = ep.addr.sin_port;
                            logLine("[room " + room + "] device endpoint updated via id " + *deviceId +
                                    " -> " + describePeer(ep.addr));
                        }
                        found = &dev;
                        break;
                    }
                }
            }
            if (!found) {
                for (auto& dev : entry.devices) {
                    if (sameEndpoint(dev.ep, ep)) {
                        found = &dev;
                        break;
                    }
                }
            }
            if (!found) {
                entry.devices.push_back(Device{ep, deviceId.value_or("")});
                found = &entry.devices.back();
                logLine("[room " + room + "] device joined from " + describePeer(ep.addr) +
                        (deviceId ? (" id=" + *deviceId) : "") +
                        " (devices=" + std::to_string(entry.devices.size()) +
                        ", operators=" + std::to_string(entry.operators.size()) + ")");
            } else {
                if (found->id.empty() && deviceId) {
                    found->id = *deviceId;
                }
            }
            found->ep.lastSeen = now;
            prune(entry.operators, now);
            prune(entry.devices, now);

            // Telemetry (type 0x01) -> operators only
            bool handled = false;
            if (!payload.empty() && payload[0] == kTelemetryType) {
                if (payload.size() < kTelemetryMinLen) {
                    logLine("[room " + room + "] telemetry too short (" +
                            std::to_string(payload.size()) + " bytes) from " + describePeer(ep.addr));
                } else {
                    for (const auto& op : entry.operators) {
                        sendPayload(sock, op.addr, payload);
                    }
                    handled = true;
                }
            }
            // Command (type 0x10) -> other devices + operators
                if (!payload.empty() && payload[0] == kCommandType) {
                    if (payload.size() < kCommandMinLen) {
                        logLine("[room " + room + "] command too short (" +
                                std::to_string(payload.size()) + " bytes) from " + describePeer(ep.addr));
                    } else {
                    for (const auto& dev : entry.devices) {
                        if (deviceId && !dev.id.empty() && dev.id == *deviceId) {
                            continue;  // don't echo slow-down back to sender, even if port changed
                        }
                        if (!deviceId && sameEndpoint(dev.ep, ep)) {
                            continue;
                        }
                        sendPayload(sock, dev.ep.addr, payload);
                    }
                        for (const auto& op : entry.operators) {
                            sendPayload(sock, op.addr, payload);
                        }
                    handled = true;
                }
            }
            if (!payload.empty() && !handled) {
                logLine("[room " + room + "] ignored device payload type " + hexByte(payload[0]) +
                        " from " + describePeer(ep.addr));
            } else if (payload.empty()) {
                logLine("[room " + room + "] device sent empty payload from " + describePeer(ep.addr));
            }
        } else {  // operator
            bool known = false;
            for (auto& op : entry.operators) {
                if (sameEndpoint(op, ep)) {
                    op.lastSeen = now;
                    known = true;
                    break;
                }
            }
            if (!known) {
                entry.operators.push_back(ep);
                logLine("[room " + room + "] operator joined from " + describePeer(ep.addr) +
                        " (operators=" + std::to_string(entry.operators.size()) +
                        ", devices=" + std::to_string(entry.devices.size()) + ")");
            }
            prune(entry.operators, now);
            prune(entry.devices, now);

            // Forward operator payloads to all devices in room
            if (payload.empty()) {
                logLine("[room " + room + "] operator sent empty payload from " + describePeer(ep.addr));
                return;
            }
            if (payload[0] != kCommandType) {
                logLine("[room " + room + "] operator payload type " + hexByte(payload[0]) +
                        " ignored from " + describePeer(ep.addr));
                return;
            }
            if (payload.size() < kCommandMinLen) {
                logLine("[room " + room + "] operator command too short (" +
                        std::to_string(payload.size()) + " bytes) from " + describePeer(ep.addr));
                return;
            }
            for (const auto& dev : entry.devices) {
                sendPayload(sock, dev.ep.addr, payload);
            }
        }

        // Slow-down powerup: broadcast to all devices across rooms
        if (isSlowDown) {
            broadcastSlowDown(sock, ep, room, deviceId);
        }
    }

private:
    struct RoomEntry {
        std::vector<Device> devices;
        std::vector<Endpoint> operators;
    };

    std::unordered_map<std::string, RoomEntry> rooms_;

    void prune(std::vector<Endpoint>& eps, const std::chrono::system_clock::time_point& now) {
        const auto cutoff = now - std::chrono::seconds(60);
        eps.erase(std::remove_if(eps.begin(), eps.end(), [&](const Endpoint& e) {
                      return e.lastSeen < cutoff;
                  }),
                  eps.end());
    }

    void prune(std::vector<Device>& devices, const std::chrono::system_clock::time_point& now) {
        const auto cutoff = now - std::chrono::seconds(60);
        devices.erase(std::remove_if(devices.begin(), devices.end(), [&](const Device& d) {
                          return d.ep.lastSeen < cutoff;
                      }),
                      devices.end());
    }

    void sendPayload(int sock, const sockaddr_in& to, const std::vector<uint8_t>& payload) {
        if (payload.empty()) {
            logLine("ignored empty payload to " + describePeer(to));
            return;
        }
        ssize_t sent = ::sendto(sock,
                                payload.data(),
                                payload.size(),
                                0,
                                reinterpret_cast<const sockaddr*>(&to),
                                sizeof(to));
        if (sent < 0) {
            std::perror("[UDP] sendto");
        } else if (sent != static_cast<ssize_t>(payload.size())) {
            logLine("short send to " + describePeer(to) + " (" + std::to_string(sent) +
                    "/" + std::to_string(payload.size()) + " bytes)");
        }
    }

    void broadcastSlowDown(int sock,
                           const Endpoint& origin,
                           const std::string& originRoom,
                           const std::optional<std::string>& originId) {
        size_t delivered = 0;
        size_t failed = 0;
        for (const auto& [room, entry] : rooms_) {
            for (const auto& dev : entry.devices) {
                if (originId && !dev.id.empty() && dev.id == *originId) {
                    continue;
                }
                if (!originId && sameEndpoint(dev.ep, origin)) {
                    continue;
                }
                // Minimal slow-down command frame: [type=0x10][cmd=0x05][val=1]
                uint8_t frame[3] = {kCommandType, kSlowDownCmd, 0x01};
                ssize_t sent = ::sendto(sock,
                                        frame,
                                        sizeof(frame),
                                        0,
                                        reinterpret_cast<const sockaddr*>(&dev.ep.addr),
                                        sizeof(dev.ep.addr));
                if (sent < 0) {
                    std::perror("[UDP] slow-down broadcast");
                    ++failed;
                } else {
                    ++delivered;
                    if (sent != static_cast<ssize_t>(sizeof(frame))) {
                        logLine("short slow-down send to " + describePeer(dev.ep.addr));
                    }
                }
            }
        }
        logLine("[room " + originRoom + "] slow-down triggered by " + describePeer(origin.addr) +
                (originId ? (" id=" + *originId) : "") +
                " -> delivered to " + std::to_string(delivered) + " device(s)" +
                (failed ? (", failed=" + std::to_string(failed)) : ""));
    }
};

struct Config {
    std::string host = "0.0.0.0";
    uint16_t port = 9531;
};

std::optional<Config> parseArgs(int argc, char** argv) {
    Config cfg;
    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--port" && i + 1 < argc) {
            cfg.port = static_cast<uint16_t>(std::stoi(argv[++i]));
        } else if (arg == "--host" && i + 1 < argc) {
            cfg.host = argv[++i];
        } else if (arg == "--help" || arg == "-h") {
            std::cout << "Usage: hyperdrive_ws_bridge [--host 0.0.0.0] [--port 9531]\n";
            return std::nullopt;
        }
    }
    return cfg;
}

}  // namespace

int main(int argc, char** argv) {
    auto cfgOpt = parseArgs(argc, argv);
    if (!cfgOpt) {
        return 0;
    }
    auto cfg = *cfgOpt;

    std::signal(SIGPIPE, SIG_IGN);

    int sock = ::socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) {
        std::perror("[UDP] socket");
        return 1;
    }

    int opt = 1;
    if (setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt)) < 0) {
        std::perror("[UDP] setsockopt");
        ::close(sock);
        return 1;
    }

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(cfg.port);
    if (cfg.host == "0.0.0.0") {
        addr.sin_addr.s_addr = INADDR_ANY;
    } else {
        if (inet_pton(AF_INET, cfg.host.c_str(), &addr.sin_addr) != 1) {
            std::cerr << "Invalid host: " << cfg.host << "\n";
            ::close(sock);
            return 1;
        }
    }

    if (bind(sock, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        std::perror("[UDP] bind");
        ::close(sock);
        return 1;
    }

    logLine("listening on " + cfg.host + ":" + std::to_string(cfg.port));
    RoomTable rooms;
    std::array<uint8_t, 2048> buffer{};

    while (true) {
        sockaddr_in from{};
        socklen_t fromLen = sizeof(from);
        ssize_t n = ::recvfrom(sock,
                               buffer.data(),
                               buffer.size(),
                               0,
                               reinterpret_cast<sockaddr*>(&from),
                               &fromLen);
        if (n <= 0) {
            if (errno == EINTR) {
                continue;
            }
            std::perror("[UDP] recvfrom");
            break;
        }

        auto pkt = parsePacket(buffer.data(), static_cast<size_t>(n));
        if (!pkt) {
            logLine("dropped malformed packet from " + describePeer(from));
            continue;
        }

        Endpoint ep;
        ep.addr = from;
        ep.lastSeen = std::chrono::system_clock::now();
        rooms.upsert(pkt->room, pkt->role, ep, sock, pkt->payload);
    }

    ::close(sock);
    return 0;
}
