// tiny-manga-panel-detector: static C++ NCNN INT8 daemon + <2ms bubble border rescue
//
// Usage:
//   panel_daemon <param_path> <bin_path> <imgsz> <tcp_port> [idle_secs=180]
//
// Loopback TCP protocol (127.0.0.1:<port>, line-oriented):
//   PING\n                   -> PONG\n
//   DETECT <p5_pgm_path>\n   -> [{"x":0.1,"y":0.2,"w":0.4,"h":0.3,"c":0.96},...]\n
//   QUIT\n                   -> OK\n (exits cleanly)

#include <algorithm>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include "allocator.h"
#include "net.h"

struct Box {
    float x1, y1, x2, y2, conf;
};

struct RectI {
    int x1, y1, x2, y2;
};

struct NormBox {
    float x1, y1, x2, y2;
};

// Lightweight speech-bubble straddle expander operating directly on the already-loaded
// 320px/416px grayscale PGM (<1.5ms on Kindle PW4 ARMv7, ~100KB temporary buffer).
// Finds letter/word ink blobs on white paper, clusters them into speech-bubble text
// blocks (without bridging solid vertical bubble outlines), and expands ONLY the
// specific panel edge(s) that bisect a speech bubble!
static void expand_boxes_for_bubbles(
    const unsigned char* img, int w, int h, int ch,
    const std::vector<Box>& raw_boxes,
    std::vector<Box>& out_boxes
) {
    out_boxes = raw_boxes;
    if (!img || w < 32 || h < 32 || raw_boxes.size() < 2) return;

    const int npix = w * h;
    std::vector<unsigned char> gray;
    const unsigned char* g = img;
    if (ch == 3) {
        gray.resize(npix);
        for (int i = 0; i < npix; ++i) {
            gray[i] = (unsigned char)((img[i * 3] * 77 + img[i * 3 + 1] * 150 + img[i * 3 + 2] * 29) >> 8);
        }
        g = gray.data();
    }

    const float sc = (float)std::max(w, h) / 416.0f;
    const int max_bh = std::max(7, (int)std::round(12.0f * sc));
    const int max_bw = std::max(14, (int)std::round(30.0f * sc));
    const int max_cnt = std::max(50, (int)std::round(120.0f * sc * sc));
    const int min_cnt = (sc < 0.85f) ? 2 : 3;

    std::vector<unsigned char> vis(npix, 0);
    std::vector<int> q;
    q.reserve(256);
    std::vector<RectI> glyphs;
    glyphs.reserve(256);

    for (int y = 1; y < h - 1; ++y) {
        int row_off = y * w;
        for (int x = 1; x < w - 1; ++x) {
            int idx = row_off + x;
            if (g[idx] < 165 && !vis[idx]) {
                q.clear();
                q.push_back(idx);
                vis[idx] = 1;
                int x1 = x, x2 = x, y1 = y, y2 = y;
                size_t qi = 0;
                while (qi < q.size()) {
                    int cur = q[qi++];
                    int cy = cur / w;
                    int cx = cur - cy * w;
                    if (cx < x1) x1 = cx;
                    if (cx > x2) x2 = cx;
                    if (cy < y1) y1 = cy;
                    if (cy > y2) y2 = cy;
                    if (cx > 0 && g[cur - 1] < 165 && !vis[cur - 1]) { vis[cur - 1] = 1; q.push_back(cur - 1); }
                    if (cx + 1 < w && g[cur + 1] < 165 && !vis[cur + 1]) { vis[cur + 1] = 1; q.push_back(cur + 1); }
                    if (cy > 0 && g[cur - w] < 165 && !vis[cur - w]) { vis[cur - w] = 1; q.push_back(cur - w); }
                    if (cy + 1 < h && g[cur + w] < 165 && !vis[cur + w]) { vis[cur + w] = 1; q.push_back(cur + w); }
                }
                int cnt = (int)q.size();
                int bw = x2 - x1 + 1;
                int bh = y2 - y1 + 1;
                if (bh >= 2 && bh <= max_bh && bw >= 1 && bw <= max_bw && cnt >= min_cnt && cnt <= max_cnt) {
                    float fill = (float)cnt / (float)(bw * bh);
                    if (fill >= 0.18f) {
                        int hx1 = std::max(0, x1 - 2), hy1 = std::max(0, y1 - 2);
                        int hx2 = std::min(w - 1, x2 + 2), hy2 = std::min(h - 1, y2 + 2);
                        int bright = 0, total = 0;
                        for (int py = hy1; py <= hy2; ++py) {
                            const unsigned char* rp = g + py * w;
                            for (int px = hx1; px <= hx2; ++px) {
                                if (rp[px] >= 205) ++bright;
                                ++total;
                            }
                        }
                        if (total > 0 && (float)bright / (float)total >= 0.44f) {
                            glyphs.push_back({x1, y1, x2, y2});
                        }
                    }
                }
            }
        }
    }

    const int ng = (int)glyphs.size();
    if (ng < 3) return;

    std::vector<int> parent(ng);
    for (int i = 0; i < ng; ++i) parent[i] = i;
    auto uf_find = [&](int a) {
        while (parent[a] != a) {
            parent[a] = parent[parent[a]];
            a = parent[a];
        }
        return a;
    };

    const int DX = std::max(3, (int)std::round(4.5f * sc));
    const int DY = std::max(4, (int)std::round(5.5f * sc));

    for (int i = 0; i < ng; ++i) {
        const RectI& a = glyphs[i];
        for (int j = i + 1; j < ng; ++j) {
            const RectI& b = glyphs[j];
            if (b.x1 <= a.x2 + DX && a.x1 <= b.x2 + DX &&
                b.y1 <= a.y2 + DY && a.y1 <= b.y2 + DY) {
                // Do not bridge across a continuous vertical bubble outline
                int gx1 = std::min(a.x2, b.x2);
                int gx2 = std::max(a.x1, b.x1);
                bool blocked = false;
                if (gx2 > gx1 + 1) {
                    int cy = (std::max(a.y1, b.y1) + std::min(a.y2, b.y2)) / 2;
                    if (cy >= 0 && cy < h) {
                        int min_v = 255, mid_x = gx1;
                        const unsigned char* rp = g + cy * w;
                        for (int px = gx1; px <= gx2; ++px) {
                            if (rp[px] < min_v) { min_v = rp[px]; mid_x = px; }
                        }
                        if (min_v < 90) {
                            int ylo = std::max(0, cy - 6), yhi = std::min(h - 1, cy + 6);
                            int dark = 0, tot = yhi - ylo + 1;
                            for (int py = ylo; py <= yhi; ++py) {
                                if (g[py * w + mid_x] < 130) ++dark;
                            }
                            if (tot > 0 && (float)dark / (float)tot >= 0.80f) {
                                blocked = true;
                            }
                        }
                    }
                }
                if (!blocked) {
                    int ra = uf_find(i), rb = uf_find(j);
                    if (ra != rb) parent[ra] = rb;
                }
            }
        }
    }

    struct Cluster { int x1, y1, x2, y2, cnt; };
    std::vector<Cluster> cl(ng, {w, h, -1, -1, 0});
    for (int i = 0; i < ng; ++i) {
        int r = uf_find(i);
        Cluster& c = cl[r];
        if (glyphs[i].x1 < c.x1) c.x1 = glyphs[i].x1;
        if (glyphs[i].y1 < c.y1) c.y1 = glyphs[i].y1;
        if (glyphs[i].x2 > c.x2) c.x2 = glyphs[i].x2;
        if (glyphs[i].y2 > c.y2) c.y2 = glyphs[i].y2;
        c.cnt++;
    }

    const int min_w = std::max(6, (int)std::round(9.0f * sc));
    const int min_h = std::max(7, (int)std::round(10.0f * sc));
    std::vector<NormBox> tblocks;
    for (int i = 0; i < ng; ++i) {
        const Cluster& c = cl[i];
        if (c.cnt < 3) continue;
        int bw = c.x2 - c.x1 + 1;
        int bh = c.y2 - c.y1 + 1;
        if (bw >= min_w && bh >= min_h && bw <= (int)(w * 0.36f) && bh <= (int)(h * 0.32f)) {
            int white = 0, dark = 0, tot = bw * bh;
            for (int py = c.y1; py <= c.y2; ++py) {
                const unsigned char* rp = g + py * w;
                for (int px = c.x1; px <= c.x2; ++px) {
                    if (rp[px] >= 200) ++white;
                    if (rp[px] < 165) ++dark;
                }
            }
            float wf = (float)white / (float)tot;
            float inf = (float)dark / (float)tot;
            if (wf >= 0.45f && wf <= 0.88f && inf >= 0.10f && inf <= 0.48f) {
                tblocks.push_back({
                    (float)c.x1 / (float)w,
                    (float)c.y1 / (float)h,
                    (float)(c.x2 + 1) / (float)w,
                    (float)(c.y2 + 1) / (float)h
                });
            }
        }
    }

    if (tblocks.empty()) return;

    const float MAX_EXP_X = 0.14f;
    const float MAX_EXP_Y = 0.10f;
    const float PAD_X = 0.015f;
    const float PAD_Y = 0.010f;

    for (size_t i = 0; i < raw_boxes.size(); ++i) {
        float px1 = raw_boxes[i].x1 / (float)w;
        float py1 = raw_boxes[i].y1 / (float)h;
        float px2 = raw_boxes[i].x2 / (float)w;
        float py2 = raw_boxes[i].y2 / (float)h;
        float nx1 = px1, ny1 = py1, nx2 = px2, ny2 = py2;

        for (const auto& tb : tblocks) {
            float ix1 = std::max(px1, tb.x1), iy1 = std::max(py1, tb.y1);
            float ix2 = std::min(px2, tb.x2), iy2 = std::min(py2, tb.y2);
            float iw = std::max(0.0f, ix2 - ix1);
            float ih = std::max(0.0f, iy2 - iy1);
            float tw = std::max(1e-6f, tb.x2 - tb.x1);
            float th = std::max(1e-6f, tb.y2 - tb.y1);
            float ov = (iw * ih) / (tw * th);
            if (ov >= 0.12f && ov <= 0.96f) {
                if (tb.x1 < px1 && (px1 - tb.x1) <= MAX_EXP_X && ih >= th * 0.50f) {
                    nx1 = std::min(nx1, std::max(0.0f, tb.x1 - PAD_X));
                }
                if (tb.x2 > px2 && (tb.x2 - px2) <= MAX_EXP_X && ih >= th * 0.50f) {
                    nx2 = std::max(nx2, std::min(1.0f, tb.x2 + PAD_X));
                }
                if (tb.y1 < py1 && (py1 - tb.y1) <= MAX_EXP_Y && iw >= tw * 0.50f) {
                    ny1 = std::min(ny1, std::max(0.0f, tb.y1 - PAD_Y));
                }
                if (tb.y2 > py2 && (tb.y2 - py2) <= MAX_EXP_Y && iw >= tw * 0.50f) {
                    ny2 = std::max(ny2, std::min(1.0f, tb.y2 + PAD_Y));
                }
            }
        }

        out_boxes[i].x1 = nx1 * (float)w;
        out_boxes[i].y1 = ny1 * (float)h;
        out_boxes[i].x2 = nx2 * (float)w;
        out_boxes[i].y2 = ny2 * (float)h;
    }
}

static inline float sigmoid(float x) {
    return 1.0f / (1.0f + std::exp(-x));
}

static float box_iou(const Box& a, const Box& b) {
    float ix1 = std::max(a.x1, b.x1), iy1 = std::max(a.y1, b.y1);
    float ix2 = std::min(a.x2, b.x2), iy2 = std::min(a.y2, b.y2);
    float inter = std::max(0.0f, ix2 - ix1) * std::max(0.0f, iy2 - iy1);
    float ua = (a.x2 - a.x1) * (a.y2 - a.y1) + (b.x2 - b.x1) * (b.y2 - b.y1) - inter;
    return ua > 0.0f ? inter / ua : 0.0f;
}

// Read binary P5 grayscale PGM (written directly from KOReader Blitbuffer)
// Also supports P6 binary RGB PPM for testing convenience.
static bool read_pnm(const std::string& path, int& w, int& h, int& channels, std::vector<unsigned char>& buf) {
    FILE* f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    char magic[8] = {0};
    int maxv = 0;
    if (std::fscanf(f, "%7s %d %d %d", magic, &w, &h, &maxv) != 4 || w <= 0 || h <= 0) {
        std::fclose(f);
        return false;
    }
    if (std::strcmp(magic, "P5") == 0) {
        channels = 1;
    } else if (std::strcmp(magic, "P6") == 0) {
        channels = 3;
    } else {
        std::fclose(f);
        return false;
    }
    std::fgetc(f); // consume single delimiter byte after maxv
    size_t need = (size_t)w * (size_t)h * (size_t)channels;
    buf.resize(need);
    size_t got = std::fread(buf.data(), 1, need, f);
    std::fclose(f);
    return got == need;
}

static void write_all(int fd, const std::string& s) {
    const char* p = s.data();
    size_t left = s.size();
    while (left > 0) {
        ssize_t n = ::write(fd, p, left);
        if (n <= 0) break;
        p += n;
        left -= (size_t)n;
    }
}

static std::string detect_file(
    ncnn::Net& net,
    ncnn::UnlockedPoolAllocator& blob_alloc,
    ncnn::UnlockedPoolAllocator& work_alloc,
    int imgsz,
    float conf_thr,
    const std::string& path
) {
    int w = 0, h = 0, ch = 1;
    std::vector<unsigned char> buf;
    if (!read_pnm(path, w, h, ch, buf)) {
        return "[]\n";
    }

    float scale = std::min((float)imgsz / (float)w, (float)imgsz / (float)h);
    int nw = std::max(1, (int)std::round(w * scale));
    int nh = std::max(1, (int)std::round(h * scale));
    int pad_x = (imgsz - nw) / 2;
    int pad_y = (imgsz - nh) / 2;

    int pix_type = (ch == 1) ? ncnn::Mat::PIXEL_GRAY2RGB : ncnn::Mat::PIXEL_RGB;
    ncnn::Mat in_resized = ncnn::Mat::from_pixels_resize(buf.data(), pix_type, w, h, nw, nh);

    ncnn::Mat in_pad;
    ncnn::copy_make_border(
        in_resized, in_pad,
        pad_y, imgsz - nh - pad_y,
        pad_x, imgsz - nw - pad_x,
        ncnn::BORDER_CONSTANT, 114.f
    );
    in_resized.release();

    const float norm_vals[3] = {1.f / 255.f, 1.f / 255.f, 1.f / 255.f};
    in_pad.substract_mean_normalize(nullptr, norm_vals);

    ncnn::Extractor ex = net.create_extractor();
    ex.input("in0", in_pad);

    static const char* box_blobs[3] = {"275", "334", "394"};
    static const char* cls_blobs[3] = {"293", "351", "409"};
    static const int strides[3] = {8, 16, 32};

    std::vector<Box> cands;
    for (int s = 0; s < 3; ++s) {
        ncnn::Mat bmat, cmat;
        if (ex.extract(box_blobs[s], bmat) != 0 || ex.extract(cls_blobs[s], cmat) != 0) {
            continue;
        }
        int gw = bmat.w, gh = bmat.h;
        const float* b0 = bmat.channel(0);
        const float* b1 = bmat.channel(1);
        const float* b2 = bmat.channel(2);
        const float* b3 = bmat.channel(3);
        const float* c0 = cmat.channel(0); // class 0 = manga panel
        for (int y = 0; y < gh; ++y) {
            for (int x = 0; x < gw; ++x) {
                int idx = y * gw + x;
                float score = sigmoid(c0[idx]);
                if (score < conf_thr) continue;
                float cx = x + 0.5f, cy = y + 0.5f;
                float x1 = std::max(0.f, std::min((float)w, ((cx - b0[idx]) * strides[s] - pad_x) / scale));
                float y1 = std::max(0.f, std::min((float)h, ((cy - b1[idx]) * strides[s] - pad_y) / scale));
                float x2 = std::max(0.f, std::min((float)w, ((cx + b2[idx]) * strides[s] - pad_x) / scale));
                float y2 = std::max(0.f, std::min((float)h, ((cy + b3[idx]) * strides[s] - pad_y) / scale));
                float bw = x2 - x1, bh = y2 - y1;
                if (bw >= w * 0.03f && bh >= h * 0.03f) {
                    cands.push_back({x1, y1, x2, y2, score});
                }
            }
        }
    }

    blob_alloc.clear();
    work_alloc.clear();

    std::sort(cands.begin(), cands.end(), [](const Box& a, const Box& b) { return a.conf > b.conf; });
    std::vector<Box> kept;
    for (const auto& b : cands) {
        bool dup = false;
        for (const auto& k : kept) {
            if (box_iou(b, k) > 0.55f) {
                dup = true;
                break;
            }
        }
        if (!dup) kept.push_back(b);
    }

    // Expand only panel edges bisecting speech bubbles, while keeping original structural
    // panel bounds (rx, ry, rw, rh) intact for rock-solid reading-order sorting!
    std::vector<Box> expanded;
    expand_boxes_for_bubbles(buf.data(), w, h, ch, kept, expanded);
    buf.clear();
    buf.shrink_to_fit();

    // Emit normalized [0..1] display crop (x,y,w,h) + raw structural frame (rx,ry,rw,rh)
    std::string out = "[";
    char tmp[240];
    for (size_t i = 0; i < expanded.size(); ++i) {
        if (i > 0) out += ",";
        float vx = expanded[i].x1 / (float)w;
        float vy = expanded[i].y1 / (float)h;
        float vw = (expanded[i].x2 - expanded[i].x1) / (float)w;
        float vh = (expanded[i].y2 - expanded[i].y1) / (float)h;
        float rx = kept[i].x1 / (float)w;
        float ry = kept[i].y1 / (float)h;
        float rw = (kept[i].x2 - kept[i].x1) / (float)w;
        float rh = (kept[i].y2 - kept[i].y1) / (float)h;
        std::snprintf(tmp, sizeof(tmp),
            "{\"x\":%.4f,\"y\":%.4f,\"w\":%.4f,\"h\":%.4f,\"rx\":%.4f,\"ry\":%.4f,\"rw\":%.4f,\"rh\":%.4f,\"c\":%.3f}",
            vx, vy, vw, vh, rx, ry, rw, rh, kept[i].conf);
        out += tmp;
    }
    out += "]\n";
    return out;
}

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int) { g_stop = 1; }

int main(int argc, char** argv) {
    if (argc < 5) {
        std::fprintf(stderr, "Usage: %s <param> <bin> <imgsz> <port> [idle_secs=180]\n", argv[0]);
        return 1;
    }
    const char* param_path = argv[1];
    const char* bin_path = argv[2];
    int imgsz = std::atoi(argv[3]);
    int port = std::atoi(argv[4]);
    int idle_secs = (argc >= 6) ? std::atoi(argv[5]) : 180;
    float conf_thr = 0.30f;

    std::signal(SIGPIPE, SIG_IGN);
    std::signal(SIGINT, on_sig);
    std::signal(SIGTERM, on_sig);

    ncnn::UnlockedPoolAllocator blob_alloc;
    ncnn::UnlockedPoolAllocator work_alloc;
    blob_alloc.set_size_compare_ratio(0.0f);
    work_alloc.set_size_compare_ratio(0.0f);

    ncnn::Net net;
    net.opt.num_threads = 1;
    net.opt.lightmode = true;
    net.opt.use_local_pool_allocator = false;
    net.opt.blob_allocator = &blob_alloc;
    net.opt.workspace_allocator = &work_alloc;
    net.opt.use_int8_inference = true;
    net.opt.use_fp16_packed = true;
    net.opt.use_fp16_storage = true;
    net.opt.use_fp16_arithmetic = false;
    net.opt.use_packing_layout = true;

    if (net.load_param(param_path) != 0 || net.load_model(bin_path) != 0) {
        std::fprintf(stderr, "Failed to load NCNN model: %s / %s\n", param_path, bin_path);
        return 2;
    }

    int srv = ::socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) return 3;

    int yes = 1;
    ::setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    std::memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((uint16_t)port);
    if (::bind(srv, (struct sockaddr*)&addr, sizeof(addr)) != 0 || ::listen(srv, 4) != 0) {
        ::close(srv);
        return 4;
    }

    while (!g_stop) {
        struct pollfd pfd;
        pfd.fd = srv;
        pfd.events = POLLIN;
        int pr = ::poll(&pfd, 1, idle_secs * 1000);
        if (pr <= 0) {
            break; // Idle timeout or signal -> exit cleanly and free RAM
        }

        int cli = ::accept(srv, nullptr, nullptr);
        if (cli < 0) continue;

        std::string line;
        char ch;
        while (line.size() < 2048) {
            ssize_t n = ::read(cli, &ch, 1);
            if (n <= 0 || ch == '\n') break;
            if (ch != '\r') line.push_back(ch);
        }

        if (line == "PING") {
            write_all(cli, "PONG\n");
        } else if (line == "QUIT") {
            write_all(cli, "OK\n");
            ::close(cli);
            break;
        } else if (line.rfind("DETECT ", 0) == 0) {
            std::string img_path = line.substr(7);
            std::string res = detect_file(net, blob_alloc, work_alloc, imgsz, conf_thr, img_path);
            write_all(cli, res);
        } else {
            write_all(cli, "[]\n");
        }
        ::close(cli);
    }

    ::close(srv);
    return 0;
}
