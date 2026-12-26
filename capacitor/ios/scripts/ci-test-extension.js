// CI only, never shipped: ios.yml copies this into the Simulator app's extension folder, so the
// backend's own download API fetches the runner's local HLS stream of the js-remux fixtures
// (Big Buck Bunny, CC BY 3.0, see capacitor/test-fixtures/js-remux/README.md).
module.exports = {
  name: "citest",
  async AnimeInfo() {
    return null;
  },
  async fetchEpisode() {
    return { episodes: [], hasNextPage: false };
  },
  async fetchEpisodeSources() {
    return {
      sources: [{ url: "http://127.0.0.1:18546/ci.m3u8", isM3U8: true, quality: "360p" }],
      subtitles: [],
    };
  },
};
