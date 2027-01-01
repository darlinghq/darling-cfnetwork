//
//  nsurlsession-websocket-frame.c
//  CFNetwork
//
//  Copyright (C) 2027 Lubos Dolezel
//
//  Darling is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
#include "../src/URL/NSURLSessionWebSocketFrame.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void examples(void)
{
    // RFC 6455 section 5.7 gives masked and unmasked encodings of "Hello".
    static const uint8_t server[] = {0x81, 5, 'H', 'e', 'l', 'l', 'o'};
    static const uint8_t client[] = {0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58};
    static const uint8_t mask[] = {0x37, 0xfa, 0x21, 0x3d};
    uint8_t output[WebSocketMaximumHeaderLength + 5];
    size_t headerLength = _WebSocketWriteClientHeader(output, kOpcodeText, 5, mask);
    memcpy(output + headerLength, "Hello", 5);
    _WebSocketMaskPayload(output + headerLength, 5, mask);
    assert(headerLength + 5 == sizeof(client));
    assert(memcmp(client, output, sizeof(client)) == 0);

    WebSocketFrame frame;
    for (size_t i = 0; i < sizeof(server); i++)
        assert(_WebSocketReadServerFrame(server, i, false, 0, 5, &frame) == WebSocketFrameIncomplete);
    assert(_WebSocketReadServerFrame(server, sizeof(server), false, 0, 5, &frame) == WebSocketFrameComplete);
    assert(frame.final && frame.opcode == kOpcodeText && frame.headerLength == 2 && frame.payloadLength == 5);
    assert(_WebSocketReadServerFrame(client, sizeof(client), false, 0, 5, &frame) == WebSocketFrameInvalid);

    // The same RFC example split into two frames, with a ping in between.
    static const uint8_t first[] = {0x01, 3, 'H', 'e', 'l'};
    static const uint8_t ping[] = {0x89, 0};
    static const uint8_t last[] = {0x80, 2, 'l', 'o'};
    assert(_WebSocketReadServerFrame(first, sizeof(first), false, 0, 5, &frame) == WebSocketFrameComplete);
    assert(!frame.final && frame.opcode == kOpcodeText && frame.payloadLength == 3);
    assert(_WebSocketReadServerFrame(ping, sizeof(ping), true, 3, 5, &frame) == WebSocketFrameComplete);
    assert(frame.final && frame.opcode == kOpcodePing);
    assert(_WebSocketReadServerFrame(last, sizeof(last), true, 3, 5, &frame) == WebSocketFrameComplete);
    assert(frame.final && frame.opcode == kOpcodeContinuation && frame.payloadLength == 2);
    assert(_WebSocketReadServerFrame(last, sizeof(last), true, 3, 4, &frame) == WebSocketFrameTooLarge);
    assert(_WebSocketReadServerFrame(last, sizeof(last), false, 0, 5, &frame) == WebSocketFrameInvalid);
    assert(_WebSocketReadServerFrame(first, sizeof(first), true, 3, 5, &frame) == WebSocketFrameInvalid);
}

static void lengths(void)
{
    static const uint8_t forbidden[] = {0x82, 127, 0x80, 0, 0, 0, 0, 0, 0, 0};
    static const uint8_t tooBig[] = {0x82, 127, 0x7f, 255, 255, 255, 255, 255, 255, 255};
    static const uint8_t noncanonical16[] = {0x82, 126, 0, 125};
    static const uint8_t noncanonical64[] = {0x82, 127, 0, 0, 0, 0, 0, 0, 255, 255};
    static const uint8_t extended[] = {0x82, 126, 0, 126};
    static const uint8_t splitPing[] = {0x09, 0};
    WebSocketFrame frame;
    assert(_WebSocketReadServerFrame(forbidden, sizeof(forbidden), false, 0, SIZE_MAX, &frame) == WebSocketFrameInvalid);
    assert(_WebSocketReadServerFrame(tooBig, sizeof(tooBig), false, 0, 65536, &frame) == WebSocketFrameTooLarge);
    assert(_WebSocketReadServerFrame(noncanonical16, sizeof(noncanonical16), false, 0, SIZE_MAX, &frame) == WebSocketFrameInvalid);
    assert(_WebSocketReadServerFrame(noncanonical64, sizeof(noncanonical64), false, 0, SIZE_MAX, &frame) == WebSocketFrameInvalid);
    assert(_WebSocketReadServerFrame(splitPing, sizeof(splitPing), false, 0, 0, &frame) == WebSocketFrameInvalid);
    for (size_t i = 0; i <= sizeof(extended); i++)
        assert(_WebSocketReadServerFrame(extended, i, false, 0, 126, &frame) == WebSocketFrameIncomplete);
    uint8_t full[130] = {0x82, 126, 0, 126};
    assert(_WebSocketReadServerFrame(full, sizeof(full), false, 0, 126, &frame) == WebSocketFrameComplete);
    assert(frame.headerLength == 4 && frame.payloadLength == 126);
}

static uint32_t nextRandom(uint32_t *state)
{
    *state ^= *state << 13;
    *state ^= *state >> 17;
    *state ^= *state << 5;
    return *state;
}

int main(void)
{
    examples();
    lengths();

    uint32_t randomState = 0x6455;
    for (size_t trial = 0; trial < 100000; trial++)
    {
        size_t length = nextRandom(&randomState) % 256;
        uint8_t input[length + 1];
        for (size_t i = 0; i < length; i++)
            input[i] = nextRandom(&randomState);
        bool continuing = nextRandom(&randomState) & 1;
        size_t fragments = continuing ? nextRandom(&randomState) % 256 : 0;
        size_t limit = nextRandom(&randomState) % 512;
        WebSocketFrame frame;
        if (_WebSocketReadServerFrame(input + 1, length, continuing, fragments, limit, &frame) == WebSocketFrameComplete)
        {
            assert(frame.headerLength <= length);
            assert(frame.payloadLength <= length - frame.headerLength);
        }
    }
    puts("PASS: RFC 6455 WebSocket frames and 100000 random inputs");
    return 0;
}
