#!/usr/bin/env ruby
# encoding: utf-8

require 'fileutils'
require 'json'
require 'shellwords'

# Disable STDOUT buffering - required for realtime logging
STDOUT.sync = true
STDERR.sync = true

class Deployer
  PUBSPEC_PATH = 'pubspec.yaml'
  IOS_CONFIG_PATH = 'ios'
  PROJECTS_PATH = 'lib/conf/sermobplus-projects'
  CURRENT_PROJECT_FILE = 'sermobileboss.txt'

  class << self
    attr_accessor :project_root
  end

  def self.flutter_root
    @project_root || Dir.pwd
  end

  def self.android_path
    File.join(flutter_root, 'android')
  end

  def self.ios_path
    File.join(flutter_root, 'ios')
  end

  def self.log(emoji, message)
    puts "#{emoji} #{message}"
  end

  def self.log_error(message)
    STDERR.puts "❌ ERROR: #{message}"
  end

  def self.run_command(command, description)
    log("⚙️", description)
    success = system(command)
    if success
      log("✅", "#{description} - Completed")
    else
      log_error("#{description} - Failed")
    end
    success
  end

  # Runs `fastlane <lane>` in dir. When Apple rejects an uploaded build (e.g. ITMS-90683, a missing
  # Info.plist purpose string, which only comes by email), the build never shows up in App Store
  # Connect and deliver waits for it forever. Stops fastlane after BUILD_WAIT_MINUTES (default 30)
  # of "Waiting for the build to show up"; a build that shows up is waited for as long as it takes.
  def self.run_fastlane(dir, description)
    log("⚙️", description)
    limit = (ENV['BUILD_WAIT_MINUTES'] || 30).to_i * 60
    waiting_since = nil
    timed_out = false
    io = IO.popen(['fastlane', fastlane_lane], chdir: dir)
    watchdog = Thread.new do
      loop do
        sleep 15
        next unless waiting_since && Time.now - waiting_since > limit
        timed_out = true
        system('pkill', '-TERM', '-P', io.pid.to_s) # fastlane's own child processes keep the output open
        Process.kill('TERM', io.pid) rescue nil
        break
      end
    end
    io.each_line do |line|
      puts line
      waiting_since ||= Time.now if line.include?('Waiting for the build to show up')
      waiting_since = nil if line.include?('finish processing')
    end
    io.close
    watchdog.kill
    if timed_out
      log_error("#{description} - Apple didn't show the uploaded build in #{limit / 60} minutes. It was most likely rejected: check the App Store Connect email (ITMS-...), fix it and deploy again.")
      return false
    end
    success = $?.success?
    success ? log("✅", "#{description} - Completed") : log_error("#{description} - Failed")
    success
  end

  # Fastlane upload of one store, remembered for the deploy history.
  def self.upload(platform, dir, description)
    (@results ||= {})[platform] = run_fastlane(dir, description)
  end

  # ============ DEPLOY HISTORY ============
  HISTORY_FILE = 'sermobileboss_deploy_history.json'

  # Appends one entry per store the deploy was meant for (a platform that never got to its upload
  # counts as failed). Runs when the script ends, so a build that fails or is stopped is recorded too.
  def self.record_history(platforms)
    project = get_current_project || File.basename(flutter_root)
    version = (get_project_version(project) rescue nil) || get_current_version || ENV['DEPLOY_VERSION']
    file = File.join(flutter_root, HISTORY_FILE)
    history = (JSON.parse(File.read(file)) rescue [])
    history = [] unless history.is_a?(Array)
    platforms.each do |platform|
      history << {
        'at' => Time.now.strftime('%Y-%m-%dT%H:%M:%S%:z'),
        'app' => project,
        'version' => version,
        'store' => platform == :ios ? 'apple' : 'google_play',
        'track' => test_track? ? 'test' : 'production',
        'status' => (@results || {})[platform] ? 'success' : 'failed',
      }
    end
    File.write(file, JSON.pretty_generate(history))
  rescue => e
    log_error("Could not save the deploy history: #{e.message}")
  end

  # ============ DISK SPACE ============

  def self.free_gb
    `df -k #{Dir.home.shellescape}`.lines.last.split[3].to_i / 1024 / 1024
  end

  # A build needs ~10-15 GB. When less than MIN_FREE_GB (default 20) is free, deletes caches that
  # builds recreate: Xcode DerivedData, Xcode archives older than 30 days, and the Gradle caches
  # and wrappers of Gradle versions other than this project's (the current one is kept, so no
  # running Gradle daemon is broken and the dependency downloads in modules-2 stay).
  def self.free_disk_space
    min = (ENV['MIN_FREE_GB'] || 20).to_i
    before = free_gb
    return if before >= min

    log("🧹", "Only #{before} GB free (less than #{min} GB), deleting old Xcode and Gradle caches...")
    xcode = File.join(Dir.home, 'Library/Developer/Xcode')
    old = Dir.glob(File.join(xcode, 'DerivedData/*'))
    old += Dir.glob(File.join(xcode, 'Archives/*')).select { |d| File.mtime(d) < Time.now - 30 * 86400 }

    wrapper = Dir.glob(File.join(android_path, 'gradle/wrapper/gradle-wrapper.properties')) +
              Dir.glob(File.join(ENV['FASTLANE_ANDROID_DIR'].to_s, '..', 'gradle/wrapper/gradle-wrapper.properties'))
    current = wrapper.map { |f| File.read(f)[/gradle-([\d.]+)-(?:all|bin)\.zip/, 1] }.compact.first
    if current
      gradle = File.join(Dir.home, '.gradle')
      old += Dir.glob(File.join(gradle, 'caches/*')).select { |d| File.basename(d) =~ /\A\d+(\.\d+)+\z/ && File.basename(d) != current }
      old += Dir.glob(File.join(gradle, 'wrapper/dists/gradle-*')).reject { |d| File.basename(d).start_with?("gradle-#{current}-") }
    end

    old.each { |d| FileUtils.rm_rf(d) }
    log("✅", "Deleted #{old.size} cache folders, #{free_gb} GB free now (was #{before} GB)")
  rescue => e
    log("⚠️", "Couldn't free disk space: #{e.message}")
  end

  # ============ STORE LOCALES ============

  # The Fastfile writes release notes only for the app's store locales (STORE_LOCALES_*,
  # fetched from the store by the app), but deliver/supply upload every locale folder under
  # fastlane/metadata and create that language in the store if the app doesn't have it.
  # In a sermobileboss workspace those folders are shared by every app, so folders left over
  # from another app's deploy would add its languages to this one — remove their release notes.
  def self.prune_stale_release_notes
    log("🌍", "Store locales: iOS=#{ENV['STORE_LOCALES_IOS']}  Android=#{ENV['STORE_LOCALES_ANDROID']}")
    prune_release_notes(File.join(ios_path, 'fastlane', 'metadata'), ENV['STORE_LOCALES_IOS'], 'release_notes.txt')
    prune_release_notes(File.join(android_path, 'fastlane', 'metadata', 'android'), ENV['STORE_LOCALES_ANDROID'], 'changelogs')
  end

  def self.prune_release_notes(metadata_path, store_locales, notes_entry)
    locales = store_locales.to_s.split(',').map(&:strip).reject(&:empty?)
    return if locales.empty? || !Dir.exist?(metadata_path)

    Dir.children(metadata_path).each do |locale|
      next if locales.include?(locale) || ['default', 'review_information'].include?(locale)

      notes = File.join(metadata_path, locale, notes_entry)
      next unless File.exist?(notes)

      FileUtils.rm_rf(notes)
      dir = File.dirname(notes)
      Dir.rmdir(dir) if Dir.empty?(dir)
      log("🧹", "Removed #{locale} release notes (not a store language of this app)")
    end
  end

  # ============ VERSION ============
  DEFAULT_VERSION = "1.0.0+1"  # Used only when no version can be found anywhere

  def self.get_current_project
    project_file = File.join(flutter_root, CURRENT_PROJECT_FILE)
    return nil unless File.exist?(project_file)
    File.read(project_file).strip
  end

  def self.get_current_version
    pubspec = File.join(flutter_root, PUBSPEC_PATH)
    return nil unless File.exist?(pubspec)
    content = File.read(pubspec)
    match = content.match(/version:\s*([^\s]+)/)
    match ? match[1] : nil
  end

  # Read the version from the project's own version.json file
  def self.get_project_version(project)
    return nil unless project
    version_file = File.join(flutter_root, PROJECTS_PATH, project, 'version.json')
    return nil unless File.exist?(version_file)

    begin
      content = File.read(version_file)
      data = JSON.parse(content)
      data["version"]
    rescue
      nil
    end
  end

  # The store versions (`android`, `ios`) the store sync last wrote to the project's version.json.
  def self.get_store_versions(project)
    data = JSON.parse(File.read(File.join(flutter_root, PROJECTS_PATH, project, 'version.json'))) rescue {}
    data.is_a?(Hash) ? data.values_at('android', 'ios').compact : []
  end

  # Fetches this one project's store versions into its version.json (sync_versions.rb, the same
  # sync as the Sync button) so the bump below starts from what the stores have now. A failed or
  # slow sync only warns: the deploy goes on with the versions the last sync saved.
  def self.sync_store_versions(project)
    log("🔄", "Syncing the store versions of #{project}")
    script = File.join(__dir__, 'sync_versions.rb')
    pid = Process.spawn({ 'SYNC_PROJECT' => project }, 'ruby', script, flutter_root, project, pgroup: true)
    deadline = Time.now + (ENV['SYNC_WAIT_MINUTES'] || 5).to_f * 60
    status = nil
    sleep 1 until (status = Process.wait2(pid, Process::WNOHANG)&.last) || Time.now > deadline
    unless status
      Process.kill('TERM', -pid) rescue nil
      Process.wait(pid) rescue nil
    end
    return if status&.success?
    log("⚠️", "Store version sync #{status ? 'failed' : 'timed out'}; using the versions saved by the last sync")
  end

  # The highest of `x.y.z+build` versions by x.y.z, and the highest build among them.
  def self.highest_version(versions)
    [versions.max_by { |v| v.split('+')[0].split('.').map(&:to_i) }, versions.map { |v| v.split('+')[1].to_i }.max]
  end

  def self.save_project_version(project, version)
    version_file = File.join(flutter_root, PROJECTS_PATH, project, 'version.json')
    FileUtils.mkdir_p(File.dirname(version_file))
    # Keep the other keys (store versions, syncedAt, release dates) the store sync wrote.
    data = (JSON.parse(File.read(version_file)) rescue {})
    data = {} unless data.is_a?(Hash)
    File.write(version_file, JSON.pretty_generate(data.merge("version" => version)))
    log("💾", "Project version saved: #{project} -> #{version}")
  end

  def self.update_version(new_version)
    log("🔢", "Updating version: #{new_version}")

    pubspec = File.join(flutter_root, PUBSPEC_PATH)
    content = File.read(pubspec)
    old_version = get_current_version
    log("📋", "Current version: #{old_version}")

    content.gsub!(/version:\s*[^\s]+/, "version: #{new_version}")
    File.write(pubspec, content)
    log("✅", "pubspec.yaml updated")

    marketing_version = new_version.split('+')[0]
    build_number = new_version.split('+')[1] || '1'

    info_plist = File.join(flutter_root, IOS_CONFIG_PATH, 'Runner', 'Info.plist')
    if File.exist?(info_plist)
      system("/usr/libexec/PlistBuddy -c \"Set :CFBundleShortVersionString #{marketing_version}\" #{info_plist}")
      system("/usr/libexec/PlistBuddy -c \"Set :CFBundleVersion #{build_number}\" #{info_plist}")
      log("✅", "Info.plist updated")
    end

    begin
      require 'xcodeproj'
      xcodeproj_path = File.join(flutter_root, IOS_CONFIG_PATH, 'Runner.xcodeproj')
      if File.exist?(xcodeproj_path)
        project = Xcodeproj::Project.open(xcodeproj_path)
        project.targets.each do |target|
          target.build_configurations.each do |config|
            config.build_settings['MARKETING_VERSION'] = marketing_version
            config.build_settings['CURRENT_PROJECT_VERSION'] = build_number
          end
        end
        project.save
        log("✅", "Xcode project updated")
      end
    rescue LoadError
      log("⚠️", "xcodeproj gem not found")
    end

    current_project = get_current_project
    if current_project
      save_project_version(current_project, new_version)
    end

    new_version
  end

  # ============ NATIVE SPLASH ============

  # Read the splash configuration for the project (from splash.json)
  def self.get_splash_config(project)
    return nil unless project

    project_path = File.join(flutter_root, PROJECTS_PATH, project)
    splash_config_file = File.join(project_path, 'splash.json')

    # Default values
    default_config = {
      "color" => "#FFFFFF",
      "image" => nil
    }

    # Read splash.json if present
    if File.exist?(splash_config_file)
      begin
        content = File.read(splash_config_file)
        config = JSON.parse(content)
        default_config = default_config.merge(config)
      rescue
        log("⚠️", "Failed to read splash.json, using default values")
      end
    end

    # No image in splash.json (or no splash.json), look for an image in the Launch folder
    unless default_config["image"]
      launch_path = File.join(project_path, 'Launch')
      if File.exist?(File.join(launch_path, 'splash.png'))
        default_config["image"] = "lib/conf/sermobplus-projects/#{project}/Launch/splash.png"
      elsif File.exist?(File.join(launch_path, '2x.png'))
        default_config["image"] = "lib/conf/sermobplus-projects/#{project}/Launch/2x.png"
      end
    end
    default_config
  end

  # Generate the Flutter native splash yaml file
  def self.generate_splash_yaml(project)
    config = get_splash_config(project)
    return false unless config && config["image"]

    color = config["color"] || "#FFFFFF"
    image = config["image"]

    yaml_content = <<~YAML
      flutter_native_splash:
        color: "#{color}"
        image: #{image}
        android: true
        ios: true

        android_12:
          image: #{image}
          icon_background_color: "#{color}"
    YAML

    yaml_path = File.join(flutter_root, 'flutter_native_splash.yaml')
    File.write(yaml_path, yaml_content)
    log("📝", "flutter_native_splash.yaml created")
    true
  end

  # Generate the native splash
  def self.create_native_splash
    current_project = get_current_project

    unless current_project
      # Generic (single-project) workspace: there's no per-project splash.json
      # like in sermobileboss — instead, the workspace root's
      # flutter_native_splash.yaml (if present) is used.
      yaml_path = File.join(flutter_root, 'flutter_native_splash.yaml')
      return true unless File.exist?(yaml_path) # Silently skip if no config

      log("🎨", "Generating Native Splash (flutter_native_splash.yaml)")
      return run_command("dart run flutter_native_splash:create", "Generate Native Splash")
    end

    log("🎨", "Generating Native Splash: #{current_project}")

    # Generate the yaml file
    unless generate_splash_yaml(current_project)
      log("⚠️", "Splash configuration not found, skipping")
      return true # Don't treat as an error, continue
    end

    # Run the flutter native splash command
    success = run_command("dart run flutter_native_splash:create", "Generate Native Splash")

    # Clean up the temporary yaml file (optional)
    # yaml_path = File.join(flutter_root, 'flutter_native_splash.yaml')
    # File.delete(yaml_path) if File.exist?(yaml_path)

    success
  end

  # serMobilePro only (MIN_VERSION is empty elsewhere): an app below the minimum
  # version continues from it.
  def self.at_least_min_version(current)
    min = ENV['MIN_VERSION'].to_s
    return current if min.empty?

    name, build = current.split('+')
    return current unless (name.split('.').map(&:to_i) <=> min.split('.').map(&:to_i)) < 0

    log("⚠️", "Project version (#{current}) is below #{min}, starting from #{min}")
    build ? "#{min}+#{build}" : min
  end

  def self.auto_increment_version
    # First, find the active project
    current_project = get_current_project

    if current_project
      sync_store_versions(current_project)
      # Read the version from the project's own version.json, falling back to
      # pubspec.yaml, then to a hardcoded default if neither exists yet.
      own = at_least_min_version(get_project_version(current_project) || get_current_version || DEFAULT_VERSION)
      # The store may be ahead of version.json (a deploy from elsewhere, a 10-digit build like
      # 1900000000): continue from the highest so the stores never get a lower version or build.
      current, highest_build = highest_version([own, *get_store_versions(current_project)])
      log("⚠️", "The store is ahead of the project version (#{own}), continuing from #{current}") if current != own
      log("📌", "Project version: #{current}")
    else
      # Generic (single-project) workspace: the source of truth is always pubspec.yaml.
      current = get_current_version || DEFAULT_VERSION
      log("📌", "Current version (pubspec.yaml): #{current}")
    end

    # Split the version: 19.0.0+190000000
    parts = current.split('+')
    version_part = parts[0]  # 19.0.0

    # Split the version number: major.minor.patch
    version_nums = version_part.split('.')
    major = version_nums[0].to_i  # 19
    minor = version_nums[1].to_i  # 0
    patch = version_nums[2].to_i  # 0

    # Bump the patch version
    patch += 1

    # Auto-carry: if patch > 9, bump minor
    if patch > 9
      patch = 0
      minor += 1
    end

    # Auto-carry: if minor > 9, bump major
    if minor > 9
      minor = 0
      major += 1
    end

    new_version_part = "#{major}.#{minor}.#{patch}"

    # serMobilePro apps derive the build number from the version (19.0.1 -> 190001000),
    # everything else takes the previous one + 1 (stores only take a higher one)
    new_build = current_project ? major * 10000000 + minor * 100000 + patch * 1000 : parts[1].to_i + 1
    if current_project && new_build <= highest_build
      log("⚠️", "Build #{new_build} is not above the store's #{highest_build}, using #{highest_build + 1}")
      new_build = highest_build + 1
    end
    new_version ="#{new_version_part}+#{new_build}"

    log("🔼", "Auto-incrementing version: #{current} → #{new_version}")
    update_version(new_version)
    new_version
  end

  # Bumps the version unless the app explicitly opted out (BUMP_VERSION=false),
  # e.g. when the user unchecked "increment version" in the deploy dialog.
  def self.maybe_bump_version
    if ENV['BUMP_VERSION'] == 'false'
      log("📌", "Version bump skipped, deploying with the current version")
    else
      auto_increment_version
    end
  end

  # Whether the user picked the test track (TestFlight / Internal Testing) in the deploy dialog.
  def self.test_track?
    ENV['RELEASE_TRACK'] == 'test'
  end

  # Fastlane lane to run for a store: "beta" (TestFlight / Internal Testing) or "release" (production).
  def self.fastlane_lane
    test_track? ? 'beta' : 'release'
  end

  # When the deploy dialog's smoke test box is ticked, runs the project's own smoke/<platform>.sh
  # (if it has one) before anything is uploaded; a non-zero exit stops the deploy.
  def self.smoke_test(platform)
    return true unless ENV['SMOKE_TEST'] == 'true'
    script = File.join(flutter_root, 'smoke', "#{platform}.sh")
    unless File.exist?(script)
      log("⏭️", "No smoke/#{platform}.sh in this project, skipping smoke test")
      return true
    end
    run_command("bash #{script.shellescape}", "#{platform == :ios ? 'iOS' : 'Android'} smoke test")
  end

  # When the deploy asks for store screenshots, runs the project's smoke/screenshots.sh, which captures
  # .maestro/screenshots.yaml's screens and puts them where the Fastfile's release lane uploads them from
  # (the lane uploads them when STORE_SCREENSHOTS is true). TestFlight / Internal Testing show none.
  def self.store_screenshots(platform)
    return true unless ENV['STORE_SCREENSHOTS'] == 'true'
    if test_track?
      log("⏭️", "Store screenshots are only uploaded to production, skipping them")
      return true
    end
    script = File.join(flutter_root, 'smoke', 'screenshots.sh')
    unless File.exist?(script)
      log_error("No smoke/screenshots.sh in this project, can't take store screenshots")
      return false
    end
    run_command("bash #{script.shellescape} #{platform}", "#{platform == :ios ? 'iOS' : 'Android'} store screenshots")
  end

  def self.deploy_ios
    log("🍎", "Starting iOS Deploy...")
    log("📍", "Project: #{flutter_root}")
    log("🎯", "Target: #{test_track? ? 'TestFlight' : 'App Store'}")

    Dir.chdir(flutter_root) do
      # Bump version unless the user opted out
      maybe_bump_version

      # Drop release notes for locales this app doesn't have in the store
      prune_stale_release_notes

      return false unless run_command("flutter clean && flutter pub get", "Flutter setup")

      # Generate native splash (including Android 12+ support)
      create_native_splash

      return false unless run_command("cd #{ios_path} && pod install", "CocoaPods")
      return false unless smoke_test(:ios) && store_screenshots(:ios)
      return false unless upload(:ios, ios_path, test_track? ? "TestFlight deploy" : "App Store deploy")
    end

    log("✅", "iOS Deploy completed successfully!")
    true
  end

  def self.deploy_android
    log("🤖", "Starting Android Deploy...")
    log("📍", "Project: #{flutter_root}")
    log("🎯", "Target: #{test_track? ? 'Internal Testing' : 'Google Play'}")

    Dir.chdir(flutter_root) do
      # Bump version unless the user opted out
      maybe_bump_version

      # Drop release notes for locales this app doesn't have in the store
      prune_stale_release_notes

      return false unless run_command("flutter clean && flutter pub get", "Flutter setup")

      # Generate native splash (including Android 12+ support)
      create_native_splash

      return false unless run_command("flutter build appbundle", "Build App Bundle")
      return false unless smoke_test(:android) && store_screenshots(:android)
      return false unless upload(:android, android_path, test_track? ? "Internal Testing deploy" : "Google Play deploy")
    end

    log("✅", "Android Deploy completed successfully!")
    true
  end

  def self.deploy_huawei
    log("📱", "Starting Huawei Deploy...")
    log("⚠️", "Huawei AppGallery support coming soon")
    # TODO: Huawei AppGallery integration
    true
  end

  def self.deploy_all
    log("🚀", "Starting deploy to all platforms...")
    log("📍", "Project: #{flutter_root}")
    log("🎯", "Target: #{test_track? ? 'TestFlight / Internal Testing' : 'App Store / Google Play'}")

    Dir.chdir(flutter_root) do
      # Bump version (once) unless the user opted out
      maybe_bump_version

      # Drop release notes for locales this app doesn't have in the store
      prune_stale_release_notes

      return false unless run_command("flutter clean && flutter pub get", "Flutter setup")

      # Generate native splash (including Android 12+ support)
      create_native_splash

      return false unless run_command("cd #{ios_path} && pod install", "CocoaPods")
      return false unless run_command("flutter build appbundle", "Build App Bundle")
      return false unless smoke_test(:android) && smoke_test(:ios)
      return false unless store_screenshots(:android) && store_screenshots(:ios)

      # Android deploy
      log("🤖", "Uploading to #{test_track? ? 'Internal Testing' : 'Google Play'}...")
      android_success = upload(:android, android_path, "Android fastlane #{fastlane_lane}")

      # iOS deploy
      log("🍎", "Uploading to #{test_track? ? 'TestFlight' : 'App Store'}...")
      ios_success = upload(:ios, ios_path, "iOS fastlane #{fastlane_lane}")

      if android_success && ios_success
        log("✅", "Deploy to all platforms completed successfully!")
        return true
      else
        log_error("An error occurred on some platforms")
        return false
      end
    end
  end

  # Non-Flutter projects (React Native, native iOS/Android): the app has already bumped the
  # version and the project's Fastfile lanes build the app, so only the lanes run here.
  def self.lanes_only?
    ENV['PROJECT_KIND'] == 'lanes'
  end

  def self.deploy_lanes(platforms)
    log("🚀", "Target: #{test_track? ? 'TestFlight / Internal Testing' : 'App Store / Google Play'}")
    results = platforms.map do |platform|
      dir = ENV[platform == :ios ? 'FASTLANE_IOS_DIR' : 'FASTLANE_ANDROID_DIR'].to_s
      name = platform == :ios ? 'iOS' : 'Android'
      log(platform == :ios ? "🍎" : "🤖", "Starting #{name} Deploy...")
      smoke_test(platform) && upload(platform, dir, "#{name} fastlane #{fastlane_lane}")
    end
    results.all?
  end

  def self.print_usage
    puts <<~USAGE
      Usage: ruby deploy.rb <platform> [path]

      Platforms:
        ios       Deploy to App Store
        android   Deploy to Google Play
        huawei    Deploy to Huawei AppGallery
        all       Deploy to all platforms

      Examples:
        ruby deploy.rb ios /path/to/project
        ruby deploy.rb android /path/to/project
        ruby deploy.rb all /path/to/project
    USAGE
  end
end

# CLI Entry Point
if __FILE__ == $0
  platform = ARGV[0]
  project_path = ARGV[1] # Optional - project path

  # Use the given project path, otherwise fall back to the current directory
  if project_path && !project_path.empty?
    Deployer.project_root = File.expand_path(project_path)
  else
    Deployer.project_root = Dir.pwd
  end
  history_platforms = { 'ios' => [:ios], 'android' => [:android], 'all' => [:android, :ios] }[platform]
  at_exit { Deployer.record_history(history_platforms) } if history_platforms
  Deployer.free_disk_space if %w[ios android huawei all].include?(platform)

  if Deployer.lanes_only? && %w[ios android all].include?(platform)
    platforms = platform == 'all' ? [:android, :ios] : [platform.to_sym]
    exit(Deployer.deploy_lanes(platforms) ? 0 : 1)
  end

  case platform
  when 'ios'
    success = Deployer.deploy_ios
    exit(success ? 0 : 1)

  when 'android'
    success = Deployer.deploy_android
    exit(success ? 0 : 1)

  when 'huawei'
    success = Deployer.deploy_huawei
    exit(success ? 0 : 1)

  when 'all'
    success = Deployer.deploy_all
    exit(success ? 0 : 1)

  when nil, 'help', '-h', '--help'
    Deployer.print_usage
    exit 0

  else
    Deployer.log_error("Unknown platform: #{platform}")
    Deployer.print_usage
    exit 1
  end
end
