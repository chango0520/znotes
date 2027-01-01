//! 对应文章: content/stdlib/http-client.smd

const std = @import("std");
const Io = std.Io;
const http = std.http;

test "http.Client fetch GET and request POST against loopback server" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const bind_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try bind_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const MockServer = struct {
        listener: *Io.net.Server,
        io: Io,
        saw_auth: bool = false,
        saw_body: bool = false,
        failed: bool = false,

        fn run(self: *@This()) void {
            // Round 1: GET /health
            {
                const stream = self.listener.accept(self.io) catch {
                    self.failed = true;
                    return;
                };
                defer stream.close(self.io);

                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var sw = stream.writer(self.io, &wbuf);
                var srv = http.Server.init(&sr.interface, &sw.interface);
                var req = srv.receiveHead() catch {
                    self.failed = true;
                    return;
                };
                req.respond("ok\n", .{ .keep_alive = false }) catch {
                    self.failed = true;
                    return;
                };
            }

            // Round 2: POST /echo with Authorization header + JSON body
            {
                const stream = self.listener.accept(self.io) catch {
                    self.failed = true;
                    return;
                };
                defer stream.close(self.io);

                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = stream.reader(self.io, &rbuf);
                var sw = stream.writer(self.io, &wbuf);
                var srv = http.Server.init(&sr.interface, &sw.interface);
                var req = srv.receiveHead() catch {
                    self.failed = true;
                    return;
                };

                var hit = req.iterateHeaders();
                while (hit.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "authorization") and
                        std.mem.eql(u8, h.value, "Bearer demo-token"))
                    {
                        self.saw_auth = true;
                    }
                }

                var body_buf: [1024]u8 = undefined;
                const br = req.readerExpectContinue(&body_buf) catch {
                    self.failed = true;
                    return;
                };
                const received = br.allocRemaining(std.heap.page_allocator, .limited(4096)) catch {
                    self.failed = true;
                    return;
                };
                defer std.heap.page_allocator.free(received);

                if (std.mem.eql(u8, received, "{\"msg\":\"hello\"}")) {
                    self.saw_body = true;
                }

                req.respond(received, .{
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                }) catch {
                    self.failed = true;
                };
            }
        }
    };

    var mock: MockServer = .{ .listener = &listener, .io = io };
    const th = try std.Thread.spawn(.{}, MockServer.run, .{&mock});

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    // 1) fetch GET
    var get_url_buf: [128]u8 = undefined;
    const get_url = try std.mem.print(&get_url_buf, "http://127.0.0.1:{d}/health", .{port});
    var get_aw: Io.Writer.Allocating = .init(gpa);
    defer get_aw.deinit();
    const get_res = try client.fetch(.{
        .location = .{ .url = get_url },
        .keep_alive = false,
        .response_writer = &get_aw.writer,
    });
    try std.testing.expectEqual(http.Status.ok, get_res.status);
    try std.testing.expectEqualStrings("ok\n", get_aw.written());

    // 2) request POST
    var post_url_buf: [128]u8 = undefined;
    const post_url = try std.mem.print(&post_url_buf, "http://127.0.0.1:{d}/echo", .{port});
    const uri = try std.Uri.parse(post_url);
    var req = try client.request(.POST, uri, .{
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "authorization", .value = "Bearer demo-token" },
        },
    });
    defer req.deinit();

    var payload = "{\"msg\":\"hello\"}".*;
    try req.sendBodyComplete(&payload);

    var redirect_buf: [1024]u8 = undefined;
    var res = try req.receiveHead(&redirect_buf);
    try std.testing.expectEqual(http.Status.ok, res.head.status);

    var transfer_buf: [4096]u8 = undefined;
    const reader = res.reader(&transfer_buf);
    const body = try reader.allocRemaining(gpa, .limited(64 * 1024));
    defer gpa.free(body);

    th.join();
    try std.testing.expect(!mock.failed);
    try std.testing.expect(mock.saw_auth);
    try std.testing.expect(mock.saw_body);
    try std.testing.expectEqualStrings("{\"msg\":\"hello\"}", body);
}
