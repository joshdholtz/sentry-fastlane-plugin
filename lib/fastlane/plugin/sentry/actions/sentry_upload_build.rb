require 'uri'
require 'net/http'
require 'json'

module Fastlane
  module Actions
    module SharedValues
      SENTRY_BUILD_INSTALL_URL = :SENTRY_BUILD_INSTALL_URL
      SENTRY_BUILD_ITMS_URL = :SENTRY_BUILD_ITMS_URL
    end

    class SentryUploadBuildAction < Action
      def self.run(params)
        Helper::SentryConfig.parse_api_params(params)

        # Resolve build path: explicit params take precedence over SharedValues defaults
        build_path, build_type = resolve_build_path(params)

        UI.user_error!("Could not find build file at path '#{build_path}'") unless File.exist?(build_path)

        case build_type
        when :xcarchive
          UI.user_error!("Path '#{build_path}' is not an xcarchive") unless File.extname(build_path) == '.xcarchive'
        when :apk
          UI.user_error!("Path '#{build_path}' is not an APK") unless File.extname(build_path).casecmp('.apk').zero?
        when :aab
          UI.user_error!("Path '#{build_path}' is not an AAB") unless File.extname(build_path).casecmp('.aab').zero?
        when :ipa
          UI.user_error!("Path '#{build_path}' is not an IPA") unless File.extname(build_path).casecmp('.ipa').zero?
        end

        command = [
          "build",
          "upload",
          File.absolute_path(build_path)
        ]

        Helper::SentryConfig.build_vcs_command(command, params)

        command << "--build-configuration" << params[:build_configuration] if params[:build_configuration]
        command << "--release-notes" << params[:release_notes] if params[:release_notes]

        unless params[:install_groups].nil?
          unless params[:install_groups].kind_of?(Enumerable)
            params[:install_groups] = [params[:install_groups]]
          end
          params[:install_groups].reject! do |e|
            e.to_s.strip.empty?
          rescue StandardError
            true
          end
          params[:install_groups].each do |group|
            command.push('--install-group').push(group)
          end
        end

        output = Helper::SentryHelper.call_sentry_cli(params, command)
        UI.success("Successfully uploaded build file: #{build_path}")

        install_url = extract_install_url(output)
        if install_url
          Actions.lane_context[SharedValues::SENTRY_BUILD_INSTALL_URL] = install_url
          UI.success("Sentry build install URL: #{install_url}")
        end

        itms_url = fetch_itms_url(params)
        if itms_url
          Actions.lane_context[SharedValues::SENTRY_BUILD_ITMS_URL] = itms_url
          UI.success("Sentry build itms-services URL: #{itms_url}")
        end

        # Upload dSYMs for iOS builds when dsym_path is provided or DSYM_OUTPUT_PATH is set
        upload_dsym_if_requested(params, build_type)

        { install_url: install_url, itms_url: itms_url }
      end

      # The sentry-cli `build upload` command prints the artifact URL on success in the form:
      #   - <path> (https://<host>/preprod/size/<id>)
      # The end-user-installable URL lives at /preprod/install/<id>/ on the same host.
      def self.extract_install_url(output)
        return nil unless output.kind_of?(String) && !output.empty?

        match = output.match(%r{https://[^\s)]+/preprod/size/(\d+)})
        return nil unless match

        host = URI.parse(match[0]).host
        "https://#{host}/preprod/install/#{match[1]}/"
      rescue URI::InvalidURIError
        nil
      end

      # Look up the most-recently-uploaded installable preprod artifact for the project
      # and wrap its plist URL in the itms-services:// scheme that iOS uses to trigger
      # the install dialog directly (this is what Sentry's own QR code points at).
      # Returns nil and logs a warning if the API call fails or the response is unexpected.
      def self.fetch_itms_url(params)
        org = params[:org_slug]
        project = params[:project_slug]
        auth_token = params[:auth_token] || ENV.fetch('SENTRY_AUTH_TOKEN', nil)
        base_url = (params[:url] || ENV['SENTRY_URL'] || 'https://sentry.io').sub(%r{/+\z}, '')

        if org.to_s.empty? || project.to_s.empty? || auth_token.to_s.empty?
          UI.verbose("Skipping itms-services URL lookup: missing org_slug, project_slug, or auth_token")
          return nil
        end

        list_uri = URI("#{base_url}/api/0/projects/#{org}/#{project}/files/installablepreprodartifact/?per_page=1")
        request = Net::HTTP::Get.new(list_uri)
        request['Authorization'] = "Bearer #{auth_token}"
        request['Accept'] = 'application/json'

        response = Net::HTTP.start(list_uri.hostname, list_uri.port, use_ssl: list_uri.scheme == 'https') do |http|
          http.request(request)
        end

        unless response.kind_of?(Net::HTTPSuccess)
          UI.important("Could not fetch itms-services URL from Sentry (HTTP #{response.code}). SENTRY_BUILD_ITMS_URL will not be set.")
          return nil
        end

        artifacts = JSON.parse(response.body)
        artifact = artifacts.kind_of?(Array) ? artifacts.first : nil
        artifact_id = artifact && (artifact['id'] || artifact['uuid'])

        unless artifact_id
          UI.important("Sentry returned no installable preprod artifact id; SENTRY_BUILD_ITMS_URL will not be set.")
          return nil
        end

        build_itms_url(base_url, org, project, artifact_id)
      rescue StandardError => e
        UI.important("Could not build itms-services URL: #{e.class}: #{e.message}")
        nil
      end

      def self.build_itms_url(base_url, org, project, artifact_id)
        plist_url = "#{base_url}/api/0/projects/#{org}/#{project}/files/installablepreprodartifact/#{artifact_id}/?response_format=plist"
        "itms-services://?action=download-manifest&url=#{URI.encode_www_form_component(plist_url)}"
      end

      #####################################################
      # @!group Documentation
      #####################################################

      def self.description
        "Upload build files (iOS .xcarchive/.ipa or Android .apk/.aab) to Sentry with optional git context"
      end

      def self.details
        "This action allows you to upload build files to Sentry. Supported formats include iOS build archives (.xcarchive), " \
          "iOS app bundles (.ipa), Android APK files (.apk), and Android App Bundles (.aab). IPA files typically don't " \
          "embed dSYMs—use the dsym_path parameter to upload symbols for proper symbolication, or call sentry_debug_files_upload " \
          "separately. The action supports optional git-related parameters for enhanced context including commit SHAs, " \
          "branch names, repository information, and pull request details. Install groups can be specified to control update " \
          "visibility between builds."
      end

      def self.available_options
        Helper::SentryConfig.common_api_config_items + [
          FastlaneCore::ConfigItem.new(key: :xcarchive_path,
                                       description: "Path to your iOS build archive (.xcarchive). Defaults to XCODEBUILD_ARCHIVE from lane context. Mutually exclusive with apk_path, aab_path, and ipa_path",
                                       optional: true,
                                       conflicting_options: [:apk_path, :aab_path, :ipa_path],
                                       verify_block: proc do |value|
                                         next if value.nil? || value.to_s.empty?

                                         UI.user_error!("Could not find xcarchive at path '#{value}'") unless File.exist?(value)
                                         UI.user_error!("Path '#{value}' is not an xcarchive") unless File.extname(value) == '.xcarchive'
                                       end),
          FastlaneCore::ConfigItem.new(key: :apk_path,
                                       description: "Path to your Android APK file (.apk). Defaults to GRADLE_APK_OUTPUT_PATH from lane context. Mutually exclusive with xcarchive_path, aab_path, and ipa_path",
                                       optional: true,
                                       conflicting_options: [:xcarchive_path, :aab_path, :ipa_path],
                                       verify_block: proc do |value|
                                         next if value.nil? || value.to_s.empty?

                                         UI.user_error!("Could not find APK at path '#{value}'") unless File.exist?(value)
                                         UI.user_error!("Path '#{value}' is not an APK") unless File.extname(value).casecmp('.apk').zero?
                                       end),
          FastlaneCore::ConfigItem.new(key: :aab_path,
                                       description: "Path to your Android App Bundle (.aab). Defaults to GRADLE_AAB_OUTPUT_PATH from lane context. Mutually exclusive with xcarchive_path, apk_path, and ipa_path",
                                       optional: true,
                                       conflicting_options: [:xcarchive_path, :apk_path, :ipa_path],
                                       verify_block: proc do |value|
                                         next if value.nil? || value.to_s.empty?

                                         UI.user_error!("Could not find AAB at path '#{value}'") unless File.exist?(value)
                                         UI.user_error!("Path '#{value}' is not an AAB") unless File.extname(value).casecmp('.aab').zero?
                                       end),
          FastlaneCore::ConfigItem.new(key: :ipa_path,
                                       description: "Path to your iOS app bundle (.ipa). Defaults to IPA_OUTPUT_PATH from lane context. For symbolication, use dsym_path or call sentry_debug_files_upload separately. Mutually exclusive with xcarchive_path, apk_path, and aab_path",
                                       optional: true,
                                       conflicting_options: [:xcarchive_path, :apk_path, :aab_path],
                                       verify_block: proc do |value|
                                         next if value.nil? || value.to_s.empty?

                                         UI.user_error!("Could not find IPA at path '#{value}'") unless File.exist?(value)
                                         UI.user_error!("Path '#{value}' is not an IPA") unless File.extname(value).casecmp('.ipa').zero?
                                       end),
          FastlaneCore::ConfigItem.new(key: :dsym_path,
                                       description: "Path to dSYM file(s) for symbolication. Use when uploading IPA (IPAs typically don't embed dSYMs). Can be a path or array of paths. Defaults to DSYM_OUTPUT_PATH from lane context for iOS builds when not specified",
                                       optional: true,
                                       type: Array,
                                       skip_type_validation: true)
        ] + Helper::SentryConfig.common_vcs_config_items + [
          FastlaneCore::ConfigItem.new(key: :build_configuration,
                                       env_name: "SENTRY_BUILD_CONFIGURATION",
                                       description: "The build configuration (e.g., 'Release', 'Debug')",
                                       optional: true,
                                       is_string: true),
          FastlaneCore::ConfigItem.new(key: :install_groups,
                                       env_name: "SENTRY_INSTALL_GROUPS",
                                       description: "One or more install groups that control update visibility between builds. \
                                       Builds with at least one matching install group will be shown updates for each other. \
                                       Specify multiple groups as an array (e.g., ['group1', 'group2']) or a single group as a string",
                                       type: Array,
                                       optional: true),
          FastlaneCore::ConfigItem.new(key: :release_notes,
                                       description: "The release notes to use for the upload",
                                       optional: true,
                                       is_string: true)
        ]
      end

      def self.return_value
        "A hash with :install_url (e.g. https://<org>.sentry.io/preprod/install/<id>/) and :itms_url (an itms-services:// URL suitable for iOS install QR codes). Either value may be nil if it could not be determined."
      end

      def self.output
        [
          ['SENTRY_BUILD_INSTALL_URL', 'The install URL of the uploaded build on Sentry preprod, if available'],
          ['SENTRY_BUILD_ITMS_URL', 'An itms-services:// URL that triggers the iOS install dialog directly when scanned, if available']
        ]
      end

      def self.authors
        ["runningcode"]
      end

      def self.is_supported?(platform)
        [:ios, :android].include?(platform)
      end

      #####################################################
      # @!group Private helpers
      #####################################################

      def self.resolve_build_path(params)
        # Explicit params take precedence over SharedValues defaults
        if params[:ipa_path] && !params[:ipa_path].to_s.empty?
          [params[:ipa_path], :ipa]
        elsif params[:xcarchive_path] && !params[:xcarchive_path].to_s.empty?
          [params[:xcarchive_path], :xcarchive]
        elsif params[:apk_path] && !params[:apk_path].to_s.empty?
          [params[:apk_path], :apk]
        elsif params[:aab_path] && !params[:aab_path].to_s.empty?
          [params[:aab_path], :aab]
        else
          # No explicit path - use SharedValues defaults
          path = Actions.lane_context[SharedValues::XCODEBUILD_ARCHIVE]
          return [path, :xcarchive] if path && !path.to_s.empty?

          path = Actions.lane_context[SharedValues::GRADLE_APK_OUTPUT_PATH]
          return [path, :apk] if path && !path.to_s.empty?

          path = Actions.lane_context[SharedValues::GRADLE_AAB_OUTPUT_PATH]
          return [path, :aab] if path && !path.to_s.empty?

          path = Actions.lane_context[SharedValues::IPA_OUTPUT_PATH]
          return [path, :ipa] if path && !path.to_s.empty?

          UI.user_error!("One of xcarchive_path, apk_path, aab_path, or ipa_path must be provided")
        end
      end

      def self.upload_dsym_if_requested(params, build_type)
        dsym_paths = Array(params[:dsym_path]).reject { |p| p.nil? || p.to_s.empty? }
        # For iOS builds, use DSYM_OUTPUT_PATH from lane context when dsym_path not specified
        if dsym_paths.empty? && [:ipa, :xcarchive].include?(build_type)
          dsym_from_context = Actions.lane_context[SharedValues::DSYM_OUTPUT_PATH]
          dsym_paths = [dsym_from_context] if dsym_from_context && !dsym_from_context.to_s.empty?
        end
        return if dsym_paths.empty?

        uploaded_count = 0
        dsym_paths.each do |path|
          next unless File.exist?(path)

          command = ["debug-files", "upload", File.absolute_path(path), "--type", "dsym"]
          Helper::SentryHelper.call_sentry_cli(params, command)
          uploaded_count += 1
        end
        if uploaded_count > 0
          UI.success("Successfully uploaded dSYM files")
        elsif dsym_paths.any?
          UI.verbose("No dSYM files were uploaded: none of the specified paths exist (#{dsym_paths.join(', ')})")
        end
      end
    end
  end
end
