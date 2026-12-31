// Transcribes many short 16 kHz WAV clips with SenseVoice, loading the model once.
// sherpa-onnx-offline can only do that by decoding all of its input as one huge padded batch.
//
// usage: sense-voice-worker <model> <tokens> <language> <threads> <workers> <batch> <clip.wav>...
// Prints, per clip, its path and then one line of result JSON, as each batch finishes.
#include "sherpa-onnx/c-api/c-api.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_BATCH 64
#define MAX_WORKERS 16

static const SherpaOnnxOfflineRecognizer *recognizer;
static char **clips;
static int clip_count, batch_size, next_clip;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static void *work(void *unused) {
  (void)unused;
  for (;;) {
    pthread_mutex_lock(&lock);
    int first = next_clip;
    next_clip += batch_size;
    pthread_mutex_unlock(&lock);
    if (first >= clip_count) return NULL;

    int n = clip_count - first < batch_size ? clip_count - first : batch_size;
    const SherpaOnnxOfflineStream *streams[MAX_BATCH];
    for (int i = 0; i < n; i++) {
      streams[i] = SherpaOnnxCreateOfflineStream(recognizer);
      const SherpaOnnxWave *wave = SherpaOnnxReadWave(clips[first + i]);
      if (!wave) {
        fprintf(stderr, "cannot read %s\n", clips[first + i]);
        exit(1);
      }
      SherpaOnnxAcceptWaveformOffline(streams[i], wave->sample_rate, wave->samples, wave->num_samples);
      SherpaOnnxFreeWave(wave);
    }
    SherpaOnnxDecodeMultipleOfflineStreams(recognizer, streams, n);

    pthread_mutex_lock(&lock);
    for (int i = 0; i < n; i++) {
      const char *json = SherpaOnnxGetOfflineStreamResultAsJson(streams[i]);
      printf("%s\n%s\n", clips[first + i], json);
      SherpaOnnxDestroyOfflineStreamResultJson(json);
      SherpaOnnxDestroyOfflineStream(streams[i]);
    }
    fflush(stdout);
    pthread_mutex_unlock(&lock);
  }
}

int main(int argc, char **argv) {
  if (argc < 8) {
    fprintf(stderr, "usage: %s model tokens language threads workers batch clip.wav...\n", argv[0]);
    return 2;
  }
  int workers = atoi(argv[5]);
  batch_size = atoi(argv[6]);
  clips = argv + 7;
  clip_count = argc - 7;
  if (workers < 1 || workers > MAX_WORKERS || batch_size < 1 || batch_size > MAX_BATCH) return 2;

  SherpaOnnxOfflineRecognizerConfig config;
  memset(&config, 0, sizeof(config));
  config.feat_config.sample_rate = 16000;
  config.feat_config.feature_dim = 80;
  config.model_config.sense_voice.model = argv[1];
  config.model_config.sense_voice.language = argv[3];
  config.model_config.sense_voice.use_itn = 0;
  config.model_config.tokens = argv[2];
  config.model_config.num_threads = atoi(argv[4]);
  config.model_config.provider = "cpu";
  config.decoding_method = "greedy_search";
  recognizer = SherpaOnnxCreateOfflineRecognizer(&config);
  if (!recognizer) return 1;

  pthread_t threads[MAX_WORKERS];
  for (int i = 0; i < workers; i++) {
    if (pthread_create(&threads[i], NULL, work, NULL)) return 1;
  }
  for (int i = 0; i < workers; i++) pthread_join(threads[i], NULL);
  SherpaOnnxDestroyOfflineRecognizer(recognizer);
  return 0;
}
