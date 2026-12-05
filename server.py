import asyncio
import sys
from pathlib import Path

from aioquic.asyncio import QuicConnectionProtocol, serve
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ProtocolNegotiated


class LocalHTTP3(QuicConnectionProtocol):
    http = None

    def quic_event_received(self, event):
        if isinstance(event, ProtocolNegotiated):
            self.http = H3Connection(self._quic)
        if self.http:
            for message in self.http.handle_event(event):
                if isinstance(message, HeadersReceived):
                    self.http.send_headers(message.stream_id, [(b":status", b"200")])
                    asyncio.get_running_loop().call_later(1.0, self.finish_response, message.stream_id)
                    self.transmit()

    def finish_response(self, stream_id):
        self.http.send_data(stream_id, b"socket-test", end_stream=True)
        self.transmit()


async def main():
    config = QuicConfiguration(is_client=False, alpn_protocols=H3_ALPN)
    config.load_cert_chain(sys.argv[1], sys.argv[2])
    server = await serve("::1", 18443, configuration=config, create_protocol=LocalHTTP3)
    Path(sys.argv[3]).touch()
    try:
        await asyncio.Event().wait()
    finally:
        server.close()


asyncio.run(main())
