"""One fixed TCP destination. No TLS termination, account data or request logs."""
import asyncio
import ipaddress
import sys


async def pump(reader, writer):
    while chunk := await asyncio.wait_for(reader.read(65536), 660):
        writer.write(chunk)
        await asyncio.wait_for(writer.drain(), 60)


async def serve(relay, listen=443, backend=8443):
    busy = 0

    async def accept(client, downstream):
        nonlocal busy
        peer = downstream.get_extra_info("peername")
        if not peer or peer[0] not in {relay, "127.0.0.1"} or busy >= 1024:
            downstream.close()
            return
        busy += 1
        upstream = None
        tasks = []
        try:
            server, upstream = await asyncio.wait_for(
                asyncio.open_connection("127.0.0.1", backend), 5)
            tasks = [asyncio.create_task(pump(client, upstream)),
                     asyncio.create_task(pump(server, downstream))]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, asyncio.TimeoutError):
            pass
        finally:
            busy -= 1
            for task in tasks:
                task.cancel()
            downstream.close()
            if upstream:
                upstream.close()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)

    listener = await asyncio.start_server(accept, "0.0.0.0", listen, reuse_port=False)
    async with listener:
        await listener.serve_forever()


if __name__ == "__main__":
    asyncio.run(serve(str(ipaddress.IPv4Address(sys.argv[1]))))
