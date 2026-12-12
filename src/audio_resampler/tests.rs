use super::{AudioResampler, AudioResamplerConfig, FixedFrameAudioResampler};
use proptest::prelude::*;

const INPUT_RATE: u32 = 24_000;
const OUTPUT_RATE: u32 = 48_000;
const CHANNELS: u16 = 2;
const CHUNK_FRAMES: usize = 240;
const CHUNK_COUNT: usize = 4;
const TONE_FREQUENCY_HZ: f32 = 997.0;
const TONE_AMPLITUDE: f32 = 0.5;
const MAX_BOUNDARY_RESIDUAL: f32 = 0.02;
const PACKETS_PER_SECOND: usize = 100;
const OUTPUT_PACKET_FRAMES: usize = OUTPUT_RATE as usize / PACKETS_PER_SECOND;
const MIN_CONTINUITY_PACKETS: usize = 2;

fn stereo_tone(frames: usize) -> Vec<f32> {
    (0..frames)
        .flat_map(|frame| {
            let phase =
                std::f32::consts::TAU * TONE_FREQUENCY_HZ * frame as f32 / INPUT_RATE as f32;
            let sample = TONE_AMPLITUDE * phase.sin();
            [sample, sample]
        })
        .collect()
}

fn maximum_boundary_residual(chunks: &[Vec<f32>]) -> f32 {
    chunks.windows(2).fold(0.0, |maximum, pair| {
        let previous = &pair[0];
        let current = &pair[1];
        let last = previous.len() - CHANNELS as usize;
        let penultimate = last - CHANNELS as usize;
        (0..CHANNELS as usize).fold(maximum, |maximum, channel| {
            let predicted = previous[last + channel]
                + (previous[last + channel] - previous[penultimate + channel]);
            maximum.max((current[channel] - predicted).abs())
        })
    })
}

fn stereo_config() -> AudioResamplerConfig {
    AudioResamplerConfig {
        input_rate: INPUT_RATE,
        output_rate: OUTPUT_RATE,
        channels: CHANNELS,
    }
}

proptest! {
    #[test]
    fn prop_audio_resampler_chunk_partition_equivalence_and_finiteness(
        input_rate in prop_oneof![Just(8_000u32), Just(16_000u32), Just(24_000u32), Just(44_100u32), Just(48_000u32)],
        output_rate in prop_oneof![Just(8_000u32), Just(16_000u32), Just(24_000u32), Just(48_000u32)],
        channels in 1u16..=2u16,
        total_frames in 16usize..=160usize,
        chunk_sizes in proptest::collection::vec(1usize..=48usize, 1..=16),
    ) {
        let cfg = AudioResamplerConfig {
            input_rate,
            output_rate,
            channels,
        };
        let input: Vec<f32> = (0..(total_frames * channels as usize))
            .map(|i| ((i as f32) * 0.13).sin() * 0.5)
            .collect();
        let mut whole = AudioResampler::new(cfg).unwrap();
        let whole_out = whole.process(&input).unwrap();

        let mut chunked = AudioResampler::new(cfg).unwrap();
        let mut chunked_out = Vec::new();
        let mut frame_pos = 0usize;
        let mut idx = 0usize;
        while frame_pos < total_frames {
            let step = chunk_sizes[idx % chunk_sizes.len()];
            idx += 1;
            let end_frame = (frame_pos + step).min(total_frames);
            let slice = &input[frame_pos * channels as usize..end_frame * channels as usize];
            let part = chunked.process(slice).unwrap();
            prop_assert!(part.iter().all(|s| s.is_finite()));
            chunked_out.extend_from_slice(&part);
            frame_pos = end_frame;
        }
        prop_assert_eq!(chunked_out, whole_out);
    }
}

#[test]
fn behavioral_fixed_frame_resampler_continuity_and_exact_frame_sizes() {
    let input = stereo_tone(CHUNK_FRAMES * CHUNK_COUNT);
    let mut resampler =
        FixedFrameAudioResampler::new(stereo_config(), OUTPUT_PACKET_FRAMES).unwrap();
    let output: Vec<_> = input
        .chunks(CHUNK_FRAMES * CHANNELS as usize)
        .flat_map(|chunk| resampler.process(chunk).unwrap())
        .collect();

    assert!(output.len() >= MIN_CONTINUITY_PACKETS);
    assert!(output
        .iter()
        .all(|packet| packet.len() == OUTPUT_PACKET_FRAMES * CHANNELS as usize));
    assert!(maximum_boundary_residual(&output) <= MAX_BOUNDARY_RESIDUAL);
}
