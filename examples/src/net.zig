//! 对应文章: content/stdlib/net.smd

const std = @import("std");
const Io = std.Io;

test "tcp loopback round trip" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const bind_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const EchoServer = struct {
        srv: *Io.net.Server,
        io: Io,
        failed: bool = false,

        fn run(self: *@This()) void {
            const stream = self.srv.accept(self.io) catch {
                self.failed = true;
                return;
            };
            defer stream.close(self.io);

            var rbuf: [256]u8 = undefined;
            var wbuf: [256]u8 = undefined;
            var sr = stream.reader(self.io, &rbuf);
            var sw = stream.writer(self.io, &wbuf);

            const line = (sr.interface.takeDelimiter('\n') catch {
                self.failed = true;
                return;
            }) orelse return;

            sw.interface.print("echo:{s}\n", .{line}) catch {
                self.failed = true;
                return;
            };
            sw.interface.flush() catch {
                self.failed = true;
            };
        }
    };

    var srv_ctx: EchoServer = .{ .srv = &server, .io = io };
    const th = try std.Thread.spawn(.{}, EchoServer.run, .{&srv_ctx});

    const target = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const client = try target.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var rbuf: [256]u8 = undefined;
    var wbuf: [256]u8 = undefined;
    var cr = client.reader(io, &rbuf);
    var cw = client.writer(io, &wbuf);

    try cw.interface.writeAll("ping\n");
    try cw.interface.flush();

    const reply = (try cr.interface.takeDelimiter('\n')).?;
    const owned = try gpa.dupe(u8, reply);
    defer gpa.free(owned);

    th.join();
    try std.testing.expect(!srv_ctx.failed);
    try std.testing.expectEqualStrings("echo:ping", owned);
}

test "udp loopback datagram round trip" {
    const io = std.testing.io;

    const any_port = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    const receiver = try any_port.bind(io, .{ .mode = .dgram });
    defer receiver.close(io);
    const sender = try any_port.bind(io, .{ .mode = .dgram });
    defer sender.close(io);

    try sender.send(io, &receiver.address, "hello udp");

    var recv_buf: [256]u8 = undefined;
    const msg = try receiver.receive(io, &recv_buf);
    try std.testing.expectEqualStrings("hello udp", msg.data);

    try receiver.send(io, &msg.from, "pong");

    var reply_buf: [256]u8 = undefined;
    const reply = try sender.receive(io, &reply_buf);
    try std.testing.expectEqualStrings("pong", reply.data);
}
