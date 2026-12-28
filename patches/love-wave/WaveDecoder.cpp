/**
 * Copyright (c) 2006-2023 LOVE Development Team
 *
 * This software is provided 'as-is', without any express or implied
 * warranty.  In no event will the authors be held liable for any damages
 * arising from the use of this software.
 *
 * Permission is granted to anyone to use this software for any purpose,
 * including commercial applications, and to alter it and redistribute it
 * freely, subject to the following restrictions:
 *
 * 1. The origin of this software must not be misrepresented; you must not
 *    claim that you wrote the original software. If you use this software
 *    in a product, an acknowledgment in the product documentation would be
 *    appreciated but is not required.
 * 2. Altered source versions must be plainly marked as such, and must not
 *    be misrepresented as being the original software.
 * 3. This notice may not be removed or altered from any source distribution.
 *
 * ALTERED VERSION (BananaOS): self-contained RIFF/WAVE PCM+float decoder
 * replacing the vendored Wuff library (which carried no license text).
 * Supports PCM 8/16/24/32-bit and IEEE float 32-bit, mono or stereo,
 * including WAVE_FORMAT_EXTENSIBLE wrappers. 8-bit PCM is passed through
 * unsigned (matching upstream getBitDepth()==8 behaviour); all other
 * formats are converted to signed 16-bit little-endian.
 **/

#include "WaveDecoder.h"

#include <cstring>
#include <cmath>
#include "common/config.h"
#include "common/Exception.h"

namespace love
{
namespace sound
{
namespace lullaby
{

static uint16_t rd16(const uint8_t *p)
{
	return (uint16_t) (p[0] | (p[1] << 8));
}

static uint32_t rd32(const uint8_t *p)
{
	return (uint32_t) p[0] | ((uint32_t) p[1] << 8)
		| ((uint32_t) p[2] << 16) | ((uint32_t) p[3] << 24);
}

static bool tagEq(const uint8_t *p, const char *tag)
{
	return memcmp(p, tag, 4) == 0;
}

WaveDecoder::WaveDecoder(Data *data, int bufferSize)
	: Decoder(data, bufferSize)
	, srcFormat(0), channels(0), sampleRate(0), bitsPerSample(0)
	, dataBeg(nullptr), dataLen(0), frame(0), pendLen(0), pendOff(0)
{
	const uint8_t *buf = (const uint8_t *) data->getData();
	size_t size = data->getSize();

	// RIFF header: "RIFF" <u32 size> "WAVE"
	if (size < 20 || !tagEq(buf, "RIFF") || !tagEq(buf + 8, "WAVE"))
		throw love::Exception("Could not open WAVE");

	bool haveFmt = false;
	bool haveData = false;
	size_t pos = 12;

	while (pos + 8 <= size)
	{
		const uint8_t *chunk = buf + pos;
		uint32_t chunkLen = rd32(chunk + 4);
		size_t body = pos + 8;
		if (body + chunkLen > size)
			chunkLen = (uint32_t) (size - body);

		if (tagEq(chunk, "fmt "))
		{
			if (chunkLen < 16)
				throw love::Exception("Could not open WAVE");
			uint16_t fmt = rd16(buf + body);
			// WAVE_FORMAT_EXTENSIBLE: real tag is the SubFormat GUID's
			// first uint16 at fmt-body offset 24 (18-byte WAVEFORMATEX
			// + validBits(2) + channelMask(4)).
			if (fmt == 0xFFFE && chunkLen >= 40)
				fmt = rd16(buf + body + 24);
			srcFormat = fmt;
			channels = rd16(buf + body + 2);
			sampleRate = rd32(buf + body + 4);
			bitsPerSample = rd16(buf + body + 14);
			haveFmt = true;
		}
		else if (tagEq(chunk, "data"))
		{
			dataBeg = buf + body;
			dataLen = chunkLen;
			haveData = true;
		}

		// Chunks are word-aligned.
		pos = body + chunkLen + (chunkLen & 1);
		if (haveFmt && haveData)
			break;
	}

	if (!haveFmt || !haveData)
		throw love::Exception("Could not open WAVE");
	if (channels == 0 || channels > 2)
		throw love::Exception("Multichannel audio not supported");
	if (sampleRate == 0)
		throw love::Exception("Could not open WAVE");

	if (srcFormat == 1)
	{
		if (bitsPerSample != 8 && bitsPerSample != 16
			&& bitsPerSample != 24 && bitsPerSample != 32)
			throw love::Exception("Could not open WAVE");
	}
	else if (srcFormat == 3)
	{
		if (bitsPerSample != 32)
			throw love::Exception("Could not open WAVE");
	}
	else
	{
		throw love::Exception("Could not open WAVE");
	}
}

WaveDecoder::~WaveDecoder()
{
}

bool WaveDecoder::accepts(const std::string &ext)
{
	static const std::string supported[] =
	{
		"wav", ""
	};

	for (int i = 0; !(supported[i].empty()); i++)
	{
		if (supported[i].compare(ext) == 0)
			return true;
	}

	return false;
}

love::sound::Decoder *WaveDecoder::clone()
{
	return new WaveDecoder(data.get(), bufferSize);
}

int WaveDecoder::frameSize() const
{
	return (int) channels * (int) (bitsPerSample / 8);
}

size_t WaveDecoder::totalFrames() const
{
	int fs = frameSize();
	if (fs <= 0)
		return 0;
	return dataLen / (size_t) fs;
}

void WaveDecoder::convertFrame(const uint8_t *src, uint8_t *dst) const
{
	if (srcFormat == 1 && bitsPerSample == 8)
	{
		memcpy(dst, src, channels); // unsigned passthrough
		return;
	}

	int16_t *out = (int16_t *) dst;
	for (int ch = 0; ch < channels; ch++)
	{
		int32_t v = 0;
		if (srcFormat == 3)
		{
			float f;
			uint32_t u = rd32(src);
			memcpy(&f, &u, sizeof(f));
			double d = f < -1.0 ? -1.0 : (f > 1.0 ? 1.0 : f);
			v = (int32_t) lrint(d * 32767.0);
		}
		else if (bitsPerSample == 16)
		{
			v = (int16_t) rd16(src);
		}
		else if (bitsPerSample == 24)
		{
			int32_t s = (int32_t) (src[0] | (src[1] << 8) | (src[2] << 16));
			if (s & 0x800000) s |= ~0xFFFFFF;
			v = s >> 8;
		}
		else // 32-bit PCM
		{
			v = (int32_t) rd32(src) >> 16;
		}
		out[ch] = (int16_t) v;
		src += bitsPerSample / 8;
	}
}

int WaveDecoder::decode()
{
	int inFrame = frameSize();
	int outFrame = channels * (getBitDepth() / 8);
	if (inFrame <= 0 || outFrame <= 0)
	{
		eof = true;
		return 0;
	}

	size_t total = totalFrames();
	size_t written = 0;
	uint8_t *dst = (uint8_t *) buffer;

	// Drain any staged partial frame first, then whole frames; stage a
	// remainder when the caller's buffer is smaller than one frame.
	while (written < (size_t) bufferSize)
	{
		if (pendOff >= pendLen)
		{
			if (frame >= total)
				break;
			convertFrame(dataBeg + frame * (size_t) inFrame, pendBuf);
			frame++;
			pendLen = outFrame;
			pendOff = 0;
		}
		size_t room = (size_t) bufferSize - written;
		size_t avail = (size_t) (pendLen - pendOff);
		size_t n = room < avail ? room : avail;
		memcpy(dst + written, pendBuf + pendOff, n);
		pendOff += (int) n;
		written += n;
	}

	if (frame >= total && pendOff >= pendLen)
		eof = true;

	return (int) written;
}

bool WaveDecoder::seek(double s)
{
	// NaN fails s >= 0; infinities would overflow the cast below.
	if (!(s >= 0.0) || !std::isfinite(s))
		return false;
	size_t f = (size_t) (s * (double) sampleRate);
	size_t total = totalFrames();
	if (f > total)
		f = total;
	frame = f;
	pendLen = 0;
	pendOff = 0;
	eof = (f >= total);
	return true;
}

bool WaveDecoder::rewind()
{
	frame = 0;
	pendLen = 0;
	pendOff = 0;
	eof = false;
	return true;
}

bool WaveDecoder::isSeekable()
{
	return true;
}

int WaveDecoder::getChannelCount() const
{
	return channels;
}

int WaveDecoder::getBitDepth() const
{
	return (srcFormat == 1 && bitsPerSample == 8) ? 8 : 16;
}

int WaveDecoder::getSampleRate() const
{
	return (int) sampleRate;
}

double WaveDecoder::getDuration()
{
	return (double) totalFrames() / (double) sampleRate;
}

} // lullaby
} // sound
} // love
