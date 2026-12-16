local SG = require(game:GetService("ReplicatedStorage").SceneGeneration.SG)
local DP = require(game:GetService("ReplicatedStorage").SceneGeneration.DP)
local Attributes = {ShelfThickness=0.2}
return {
	Attributes = Attributes,
	Schema = { ShelfThickness = { shape = false } },
	OnGenerate = function(parameters, container)
		SG.into(container, function()
			        local A=SG.attributes({ShelfThickness=0.2})
			        local s=SG.size(Vector3.new(7,9,2))
			        SG.boxes({
			            s.X,s.Y,0.18, 0,s.Y/2,s.Z/2-0.09,"edge",
			            0.3,s.Y,s.Z, -s.X/2+0.15,s.Y/2,0,"wood",
			            0.3,s.Y,s.Z, s.X/2-0.15,s.Y/2,0,"wood",
			            s.X+0.25,0.4,s.Z+0.2, 0,s.Y-0.2,0,"oak"
			        })
			        for _,f in ipairs({0.2556,0.5,0.7444}) do
			            local y=s.Y*f
			            SG.box(s.X,A.ShelfThickness,s.Z,SG.pos(0,y-A.ShelfThickness/2,0),"oak")
			            SG.box(s.X-0.4,0.12,0.12,SG.pos(0,y+0.22,-s.Z/2),"gold")
			        end
			        SG.box(s.X,0.65,0.3,SG.pos(0,0.325,-0.75),"wood")
			        local panel=SG.box(5.8,0.9,0.12,SG.pos(0,7.9,-1.04),"gold")
			        local art=DP.decal("rbxassetid://86643344880481")
			        DP.applyDecalOnFace(panel,panel.CFrame.LookVector,art)

		end, parameters.Attributes, parameters.Size)
	end,
}
