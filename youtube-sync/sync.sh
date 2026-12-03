#!/bin/bash
set -eu
umask 077
export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
export LANG=en_GB.UTF-8 LC_ALL=en_GB.UTF-8
BASE="$HOME/youtube-sync"
mkdir -p "$BASE/out"
if [ "${1:-}" != "--self-test" ]; then
  exec >> "$BASE/sync.log" 2>&1
fi
exec /usr/bin/ruby - "$@" <<'RUBY'
require 'json'
require 'yaml'
require 'time'
require 'set'
require 'open3'
require 'timeout'
require 'tmpdir'
require 'cgi'
require 'fileutils'
require 'digest'
require 'net/http'

BASE = File.expand_path('~/youtube-sync')
CHROME = File.expand_path('~/Library/Application Support/Google/Chrome')
# yt-dlp takes the newest file named Cookies anywhere under a profile, and
# Chrome's Gemini panel keeps its own Cookies file inside the profile. So give
# yt-dlp a folder holding only a link to the profile's real Cookies file.
BROWSERS = ['Profile 2', 'Profile 5'].map do |profile| # Personal and chrismdp.
  dir = File.join(BASE, 'cookies', profile)
  FileUtils.mkdir_p(dir)
  FileUtils.ln_sf(File.join(CHROME, profile, 'Cookies'), File.join(dir, 'Cookies'))
  "chrome:#{dir}"
end
# Useful short videos can be explicitly retained despite the duration filter.
SHORT_EXCEPTIONS = Set.new(['en0GuyhieQk']) # Claude Dashboards and Claude Motion.
REMOTE = 'vps:vault/youtube-transcripts/'
YTDLP = ['/opt/homebrew/bin/yt-dlp', '--ignore-config', '--no-progress',
         '--sleep-requests', '2',
         '--socket-timeout', '30', '--retries', '2']

def log(message)
  puts "#{Time.now.iso8601} #{message}"
  STDOUT.flush
end

def gameplay?(title)
  # Keep reviews and design discussions, including videos in Gaming.
  return false if title.match?(/\b(design|review|analysis|critique)\b/i)
  title.match?(/\b(play[ -]?through|let['’]?s play|gameplay|tutorial missions)\b/i) ||
    title.match?(/\bTerra Invicta\b.*\bE\d+\b/i)
end

def run(*args, limit: 300)
  output = error = nil
  status = nil
  Open3.popen3(*args, pgroup: true) do |stdin, stdout, stderr, wait|
    stdin.close
    out_reader = Thread.new { stdout.read }
    err_reader = Thread.new { stderr.read }
    begin
      Timeout.timeout(limit) { status = wait.value }
    rescue Timeout::Error
      Process.kill('TERM', -wait.pid) rescue nil
      sleep 1
      Process.kill('KILL', -wait.pid) rescue nil
      raise "Command timed out: #{args.first}"
    ensure
      output = out_reader.value
      error = err_reader.value
    end
  end
  log(error.strip) unless error.strip.empty?
  raise "Command failed (#{status.exitstatus}): #{args.first}" unless status.success?
  output
end

def transcript(vtt)
  previous = []
  chunks = []
  vtt.gsub("\r", '').split(/\n\s*\n/).each do |block|
    lines = block.lines.map(&:strip)
    i = lines.index { |line| line.match?(/\A(?:\d+:)?\d{2}:\d{2}\.\d+\s+-->/) }
    next unless i
    stamp = lines[i].split.first.split(':').map(&:to_f)
    seconds = stamp.reverse.each_with_index.sum { |n, power| n * (60 ** power) }
    clean = CGI.unescapeHTML(lines[(i + 1)..-1].join(' ').gsub(/<[^>]*>/, '')).gsub(/\s+/, ' ').strip
    next if clean.empty?
    words = clean.split
    overlap = [previous.length, words.length].min
    overlap -= 1 while overlap > 0 && previous.last(overlap) != words.first(overlap)
    fresh = words.drop(overlap)
    previous = words
    chunks << [seconds, fresh.join(' ')] unless fresh.empty?
  end
  result = []
  marker = nil
  chunks.each do |seconds, text|
    if marker.nil? || seconds - marker >= 60
      marker = seconds
      result << "\n[%02d:%02d]" % [seconds.to_i / 60, seconds.to_i % 60]
    end
    result << text
  end
  result.join(' ').strip.gsub(/ *\n */, "\n\n") + "\n"
end

SEEITDONE_API = 'https://api.seeitdone.co/api/items'
# Keep the namespace stable so a retry names the same See It Done item.
SEEITDONE_NAMESPACE = ['6e01c789b61649b2a4b67547f4954c8c'].pack('H*')
SEEITDONE_LIMIT = 99_000 # See It Done accepts 100,000; the margin covers characters it counts twice.
SEEITDONE_CUT = "\n\n[Transcript cut here: the full one is in the vault's youtube-transcripts.]\n"

def uuid5(namespace, name)
  bytes = Digest::SHA1.digest(namespace + name)[0, 16].bytes
  bytes[6] = (bytes[6] & 0x0f) | 0x50
  bytes[8] = (bytes[8] & 0x3f) | 0x80
  bytes.pack('C*').unpack1('H*').sub(/\A(.{8})(.{4})(.{4})(.{4})/, '\1-\2-\3-\4-')
end

def seeitdone_item(id, file)
  _, front, body = file.split(/^---\s*$\n/, 3)
  meta = YAML.safe_load(front)
  body = body.to_s.strip
  body = 'No English captions, so there is no transcript.' if body.empty? || body == 'transcript: none'
  content = "YouTube video I watched: #{meta['title']}\n#{meta['channel']} · #{meta['url']}\n\n#{body}\n"
  content = content[0, SEEITDONE_LIMIT - SEEITDONE_CUT.length] + SEEITDONE_CUT if content.length > SEEITDONE_LIMIT
  { 'id' => uuid5(SEEITDONE_NAMESPACE, id), 'content' => content }
end

# 409 id_taken means an earlier run already delivered this video.
def seeitdone_delivered?(status, body)
  return true if (200..299).cover?(status)
  status == 409 && (JSON.parse(body).values_at('code', 'error').include?('id_taken') rescue false)
end

def send_to_seeitdone(id, token)
  uri = URI(SEEITDONE_API)
  request = Net::HTTP::Post.new(uri, 'Authorization' => "Bearer #{token}",
                                     'Content-Type' => 'application/json', 'User-Agent' => 'youtube-sync/1')
  request.body = JSON.generate(seeitdone_item(id, File.read(File.join(BASE, 'out', "#{id}.md"))))
  response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) do |http|
    http.request(request)
  end
  raise "See It Done refused it (HTTP #{response.code})" unless seeitdone_delivered?(response.code.to_i, response.body.to_s)
end

if ARGV.include?('--self-test')
  vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nHello <c>world</c>\n\n00:00:02.000 --> 00:00:03.000\nHello world\nagain &amp; again\n\n00:01:04.000 --> 00:01:06.000\nagain &amp; again\nNext minute\n"
  result = transcript(vtt)
  raise result unless result == "[00:01] Hello world again & again\n\n[01:04] Next minute\n"
  raise 'Gameplay filter' unless gameplay?('Atlantic Chase - Tutorial Missions #7') && gameplay?('A 4p Play-through')
  raise 'Design/review filter' if gameplay?('Board Game Design Analysis') || gameplay?('World Order | Board Game Review')
  file = { 'title' => 'How to Code', 'url' => 'https://www.youtube.com/watch?v=mU8WKII1gpk',
           'channel' => 'NetworkChuck' }.to_yaml + "---\n\n[00:01] Hello world\n"
  item = seeitdone_item('mU8WKII1gpk', file)
  raise item['id'] unless item['id'] == '2882d019-7e56-5560-bbf2-a3e751b09232' # Python's uuid5.
  expected = "YouTube video I watched: How to Code\nNetworkChuck · https://www.youtube.com/watch?v=mU8WKII1gpk\n\n[00:01] Hello world\n"
  raise item['content'] unless item['content'] == expected
  long = seeitdone_item('mU8WKII1gpk', file + ('word ' * 30_000))['content']
  raise "Long transcript: #{long.length}" unless long.length <= 100_000 && long.end_with?(SEEITDONE_CUT)
  none = seeitdone_item('mU8WKII1gpk', file.sub("[00:01] Hello world\n", "transcript: none\n"))['content']
  raise none unless none.end_with?("\n\nNo English captions, so there is no transcript.\n")
  godel = seeitdone_item('_UjsTgu0-VA', file.sub('How to Code', 'Gödel').b)['content'] # As read with no UTF-8 locale.
  raise godel unless godel.start_with?("YouTube video I watched: Gödel\n")
  raise 'Delivered' unless seeitdone_delivered?(201, '') && seeitdone_delivered?(409, '{"error":"conflict","code":"id_taken"}') &&
                            seeitdone_delivered?(409, '{"error":"id_taken","message":"A record already has that id. Make a new one."}')
  raise 'Refused' if seeitdone_delivered?(409, '{"code":"other"}') || seeitdone_delivered?(401, '') || seeitdone_delivered?(500, '')
  puts 'PASS: VTT tags, entities, rolling overlap and minute markers; See It Done items'
  exit
end

lock = File.open(File.join(BASE, 'sync.sh'), 'r')
unless lock.flock(File::LOCK_EX | File::LOCK_NB)
  log('Another sync is running; exiting')
  exit
end
begin
  log("START browsers=#{BROWSERS.join(', ')}")
  seen_path = File.join(BASE, 'seen.txt')
  seen = Set.new(File.exist?(seen_path) ? File.readlines(seen_path, chomp: true) : [])
  staged = Set.new
  failures = 0
  items = [] # Videos whose transcript file goes to See It Done.
  rows = BROWSERS.flat_map do |browser|
    history = run(*YTDLP, '--cookies-from-browser', browser, '--flat-playlist', '--playlist-end', '50', '--print',
                  "%(id)s\t%(title)s\t%(channel)s", ':ythistory')
    log("HISTORY #{browser}: #{history.lines.length} entries")
    history.lines.map { |line| line.chomp.split("\t", 3) + [browser] }
  end.uniq { |row| row.first }
  rows.each do |id, title, _channel, browser|
    ytdlp = YTDLP # Public videos need no login, and logged-in fetches hang.
    raise "Unexpected history id: #{id.inspect}" unless id && id.match?(/\A[A-Za-z0-9_-]{11}\z/)
    output_path = File.join(BASE, 'out', "#{id}.md")
    if seen.include?(id) && !(SHORT_EXCEPTIONS.include?(id) && !File.exist?(output_path))
      next
    end
    if gameplay?(title.to_s)
      # Remove only this job's unshipped output if preferences changed mid-run.
      File.delete(output_path) if File.exist?(output_path)
      staged.add(id)
      next
    end
    if File.exist?(output_path)
      staged.add(id)
      items << id
      log("READY #{id}: retrying delivery of existing transcript")
      next
    end
    begin
      url = "https://www.youtube.com/watch?v=#{id}"
      metadata = JSON.parse(run(*ytdlp, '--no-playlist', '--skip-download', '--dump-single-json', url))
      reason = if Array(metadata['categories']).include?('Music')
                 'Music category'
               elsif metadata['duration'] && metadata['duration'] < 240 && !SHORT_EXCEPTIONS.include?(id)
                 "Short / under 4 minutes (#{metadata['duration']} seconds)"
               elsif metadata['webpage_url'].to_s.include?('/shorts/')
                 'YouTube Short'
               end
      if reason
        staged.add(id)
        next
      end
      raise 'Duration unavailable; retry later' unless metadata['duration']
      raise 'Live video is not complete; retry later' if %w[is_live is_upcoming post_live].include?(metadata['live_status'])
      captions = metadata.fetch('automatic_captions', {}).keys.grep(/\Aen(?:\z|[-_])/)
      body = nil
      unless captions.empty?
        Dir.mktmpdir('youtube-sync-') do |work|
          info = File.join(work, 'info.json')
          File.write(info, JSON.generate(metadata))
          # --write-subs also includes human subtitles. Disable those explicitly
          # because this job is for auto-captions only. Prefer original English.
          lang = captions.include?('en-orig') ? 'en-orig' : (captions.include?('en') ? 'en' : captions.sort.first)
          run(*ytdlp, '--load-info-json', info, '--skip-download', '--write-auto-subs',
              '--no-write-subs', '--sub-langs', lang, '--sub-format', 'vtt',
              '--sleep-subtitles', '2', '-o', File.join(work, '%(id)s.%(ext)s'))
          files = Dir.glob(File.join(work, '*.vtt'))
          raise 'Caption download produced no VTT; retry later' if files.empty?
          body = transcript(File.read(files.first))
          raise 'Caption conversion produced no text; retry later' if body.strip.empty?
        end
      end
      front = {
        'title' => metadata['title'], 'url' => url, 'channel' => metadata['channel'],
        'upload_date' => metadata['upload_date'], 'duration' => metadata['duration'],
        'watched_detected_at' => Time.now.iso8601
      }
      front['transcript'] = 'none' unless body
      temp = output_path + '.part'
      File.write(temp, front.to_yaml + "---\n\n" + (body || "transcript: none\n"))
      File.rename(temp, output_path)
      staged.add(id)
      items << id
      log("WRITE #{id} #{title}: #{body ? 'transcript saved' : 'no English auto-captions'}")
    rescue => e
      failures += 1
      log("ERROR #{id} #{title}: #{e.message}; remains unseen for retry")
    end
  end
  # Transfer completes before committing ANY new seen IDs. No remote commands
  # other than the rsync receiver; no --delete and no SSH configuration changes.
  # umask 077 makes the staged files 0600 and rsync keeps that mode on new remote files,
  # which locks the workflow user out of the vault copies.
  Dir.glob(File.join(BASE, 'out', '*.md')).each { |f| File.chmod(0o664, f) }
  run('/usr/bin/rsync', '-rt', '--include=*.md', '--exclude=*',
      '-e', '/usr/bin/env -u LC_ALL -u LANG /usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes',
      File.join(BASE, 'out') + '/', REMOTE)
  # Each video also becomes a See It Done item. A video that fails to send stays
  # unseen, so the next run sends it again under the same item id.
  unless items.empty?
    token_path = File.join(BASE, 'see-it-done-token')
    token = File.exist?(token_path) ? File.read(token_path).strip : ''
    log("ERROR See It Done token missing from #{token_path}; videos remain unseen for retry") if token.empty?
    items.each do |id|
      begin
        raise 'no token' if token.empty?
        send_to_seeitdone(id, token)
        log("SENT #{id} to See It Done")
      rescue => e
        staged.delete(id)
        failures += 1
        log("ERROR #{id} not sent to See It Done: #{e.message}; remains unseen for retry") unless token.empty?
      end
    end
  end
  temp_seen = seen_path + '.part'
  File.write(temp_seen, (seen | staged).to_a.sort.join("\n") + ((seen | staged).empty? ? '' : "\n"))
  File.rename(temp_seen, seen_path)
  log("DONE delivered; committed #{staged.length} IDs; #{failures} failures to retry")
  exit(failures.zero? ? 0 : 1)
rescue => e
  log("FAILED #{e.message}; uncommitted IDs remain unseen")
  exit 1
end
RUBY
