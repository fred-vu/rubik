# frozen_string_literal: true

# Pure fiber ordering for Runtime::Manager (G4): Kahn's algorithm over
# provides/injects/requires with legacy-alias canonicalization. Returns
# [sorted, cycled]; `example_cycle` formats one cycle edge chain (#1346).
# `satisfied:` drops edges already provided at the root context (#762).
module Rubik
  module Runtime
    module FiberOrdering
      module_function

      def sort(fibers, satisfied: nil)
        return [fibers, []] if fibers.size <= 1

        provider_map = build_provider_map(fibers)
        satisfaction = build_satisfaction_cache(satisfied)
        dependents = Hash.new { |h, k| h[k] = Set.new }
        in_degree = Hash.new(0)
        fibers.each do |consumer|
          prereqs = Set.new
          each_dependency_edge(consumer, provider_map, satisfaction) { |provider, _key| prereqs << provider }
          in_degree[consumer] = prereqs.size
          prereqs.each { |p| dependents[p] << consumer }
        end

        queue = fibers.select { |f| in_degree[f].zero? }
        sorted = []
        until queue.empty?
          curr = queue.shift
          sorted << curr
          dependents[curr].each do |dep|
            in_degree[dep] -= 1
            queue << dep if in_degree[dep].zero?
          end
        end
        [sorted, fibers - sorted]
      end

      # Returns one example directed cycle ("a --(key1)--> b --(key2)--> a") or nil (#1346).
      def example_cycle(fibers, satisfied: nil)
        return nil if fibers.size <= 1

        provider_map = build_provider_map(fibers)
        satisfaction = build_satisfaction_cache(satisfied)
        edges = Hash.new { |h, k| h[k] = [] }
        fibers.each do |consumer|
          seen = {}
          each_dependency_edge(consumer, provider_map, satisfaction) do |provider, key|
            next if seen[provider]

            seen[provider] = true
            edges[consumer] << [provider, key]
          end
        end

        state = {}
        fibers.each do |start|
          next if state[start]

          cycle = find_cycle_dfs(start, edges, state, [], {})
          return cycle.each_with_index.map { |(f, k), i| i == cycle.size - 1 ? f.name : "#{f.name} --(#{k})--> " }.join if cycle
        end
        nil
      end

      def build_provider_map(fibers)
        fibers.each_with_object({}) do |f, map|
          (f.respond_to?(:provides) ? f.provides : [f.name.downcase]).each do |k|
            (map[k] ||= []) << f
            canon = Rubik::Coeffects.canonical(k)
            (map[canon] ||= []) << f if canon && canon != k
          end
        end
      end

      # Issue #785: cache one context lookup per distinct dependency key per pass.
      def build_satisfaction_cache(satisfied)
        return nil unless satisfied

        cache = {}
        ->(key) { cache.fetch(key) { cache[key] = satisfied.call(key) } }
      end

      def each_dependency_edge(consumer, provider_map, satisfaction)
        injects = consumer.respond_to?(:inject) ? Array(consumer.inject) : []
        reqs = consumer.respond_to?(:requires) ? Array(consumer.requires) : []
        (injects + reqs).map { |d| d.to_s.downcase }.each do |k|
          next if satisfaction&.call(k)

          provider_map[k]&.each { |p| yield(p, k) if p != consumer }
          canon = Rubik::Coeffects.canonical(k)
          provider_map[canon]&.each { |p| yield(p, k) if p != consumer } if canon && canon != k
        end
      end

      def find_cycle_dfs(node, edges, state, path, index_in_path)
        state[node] = :visiting
        index_in_path[node] = path.size
        edges[node].each do |neighbor, key|
          return path[index_in_path[neighbor]..] + [[node, key], [neighbor, nil]] if state[neighbor] == :visiting
          next if state[neighbor] == :visited

          path.push([node, key])
          found = find_cycle_dfs(neighbor, edges, state, path, index_in_path)
          path.pop
          return found if found
        end
        index_in_path.delete(node)
        state[node] = :visited
        nil
      end

      private_class_method :build_provider_map, :build_satisfaction_cache, :each_dependency_edge, :find_cycle_dfs
    end
  end
end
