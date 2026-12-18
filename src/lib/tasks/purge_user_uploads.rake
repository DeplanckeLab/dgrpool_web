## Privacy: deletes the user uploads not accessed for Basic::USER_UPLOAD_RETENTION_DAYS (183) days, as the privacy
## page states. An upload is <data_dir>/tmp/<sha256>.tmp (the uploaded values) plus <data_dir>/tmp/<sha256>/ (its
## correlation and GWAS results); both are deleted. Its last access is the newest modification time of the .tmp, the
## folder and the files directly in it: Basic.record_user_access touches <sha256>/last_access whenever the results are
## viewed or downloaded, and uploads and recomputations write the other files. Only names made of 64 hex digits are
## considered (tmp/correlations/, the cache of correlations between DGRPool phenotypes, is never touched).
##
## Uploads made before this task first ran (the deployment of the privacy page) have no access record, since views
## wrote nothing before: the 183 days count from that first run for every upload. Its date is written to
## tmp/.retention_start (Basic::RETENTION_START_FILE) and never changed; delete that file only to restart the clock.
##
## Dry run by default (one "would delete" line per upload); APPLY=1 deletes (one "deleted" line per upload).
## DAYS=<n> overrides the delay (for tests). Run from the app folder:
##   bin/rails purge_user_uploads
##   APPLY=1 bin/rails purge_user_uploads
desc 'Delete user uploads (tmp/<sha256>) not accessed for 183 days; dry run unless APPLY=1'
task purge_user_uploads: :environment do
  apply = (ENV['APPLY'] == '1')
  days = Integer(ENV['DAYS'] || Basic::USER_UPLOAD_RETENTION_DAYS)
  tmp_dir = Pathname.new(APP_CONFIG[:data_dir]) + 'tmp'
  now = Time.now
  stamp = lambda { Time.now.strftime('%Y-%m-%d %H:%M:%S') }
  n_deleted = 0
  n_kept = 0
  n_errors = 0
  freed = 0

  start_file = tmp_dir + Basic::RETENTION_START_FILE
  unless start_file.exist?
    File.write(start_file, now.utc.iso8601 + "\n")
    puts "#{stamp.call} first run: retention clock started; no upload is deleted before #{(now + days * 86400).strftime('%Y-%m-%d')}"
  end
  clock_start = Time.iso8601(File.read(start_file).strip)

  hashes = Dir.children(tmp_dir).map{|e| e[/\A(\h{64})(\.tmp)?\z/, 1]}.compact.uniq.sort
  hashes.each do |h|
    input = tmp_dir + "#{h}.tmp"
    dir = tmp_dir + h
    begin
      if input.symlink? or dir.symlink?
        puts "#{stamp.call} skipped tmp/#{h}: symbolic link"
        next
      end
      paths = [input, dir].select{|p| p.exist?}
      times = paths.map{|p| p.mtime}
      times += dir.children.map{|p| p.lstat.mtime} if dir.directory?
      last_access = (times + [clock_start]).max
      age = ((now - last_access) / 86400).floor
      if age < days
        n_kept += 1
        next
      end
      size = paths.sum{|p| p.directory? ? Dir.glob("#{p}/**/*", File::FNM_DOTMATCH).sum{|f| File.file?(f) ? File.size(f) : 0} : p.size}
      if apply
        ## the input first: the run_gwas worker only queues uploads whose .tmp exists
        input.delete if input.exist?
        FileUtils.rm_rf(dir) if dir.exist?
      end
      n_deleted += 1
      freed += size
      puts "#{stamp.call} #{apply ? 'deleted' : 'would delete'} tmp/#{h} (last access #{last_access.strftime('%Y-%m-%d')}#{last_access == clock_start ? ' = clock start' : ''}, #{age} days ago, #{(size / 1e6).round(1)} MB)"
    rescue SystemCallError => e
      n_errors += 1
      puts "#{stamp.call} error on tmp/#{h}: #{e.message}"
    end
  end

  puts "#{stamp.call} purge_user_uploads#{apply ? '' : ' (dry run, APPLY=1 deletes)'}: #{n_deleted} uploads not accessed for #{days} days #{apply ? 'deleted' : 'to delete'} (#{(freed / 1e6).round(1)} MB), #{n_kept} kept, #{n_errors} errors"
  exit 1 if n_errors > 0
end
